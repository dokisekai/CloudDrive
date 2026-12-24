import CloudDriveContracts
import CloudDriveSupport
//
//  SecurityScopedBookmarkHandler.swift
//  CloudDriveCore
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  macOS 安全作用域书签处理器 (用于跨进程、跨沙箱访问外部持久化目录)
//

import Foundation

public struct SecurityScopedBookmarkHandler: Sendable {
    
    /// 从用户选择的本地目录 URL 生成持久化安全书签
    public static func createBookmark(for url: URL) throws -> Data {
        #if os(macOS)
        return try url.bookmarkData(
            options: .withSecurityScope,
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        #else
        return try url.bookmarkData(
            options: .suitableForBookmarkFile,
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        #endif
    }
    
    /// 解析已持久化的安全书签并返回访问路径及是否已过期
    public static func resolveBookmark(data: Data) throws -> (url: URL, isStale: Bool) {
        var isStale = false
        #if os(macOS)
        let resolvedURL = try URL(
            resolvingBookmarkData: data,
            options: .withSecurityScope,
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        )
        #else
        let resolvedURL = try URL(
            resolvingBookmarkData: data,
            options: [],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        )
        #endif
        return (resolvedURL, isStale)
    }
    
    /// 在安全作用域保护上下文内执行操作，并确保退出时自动释放作用域。
    ///
    /// 当解析出的书签标记为过期（`isStale == true`）时，会从已解析的 URL 重新生成
    /// 安全书签数据，并通过 `onBookmarkRefreshed` 回调交由调用方持久化，避免书签随时间
    /// silently 失效。刷新为尽力而为：仅在提供回调时执行重建，重建失败不影响本次访问。
    /// - Parameters:
    ///   - data: 已持久化的安全书签数据。
    ///   - onBookmarkRefreshed: 书签过期并成功重建时回调投递刷新后的书签数据；调用方
    ///     应将其落盘以替换旧书签。为 `nil` 时跳过重建（无消费方）。
    ///   - block: 在已获取安全作用域的 URL 上下文内执行的操作。
    public static func withSecurityScope<T>(
        for data: Data,
        onBookmarkRefreshed: ((Data) -> Void)? = nil,
        block: (URL) throws -> T
    ) throws -> T {
        let (resolvedURL, isStale) = try resolveBookmark(data: data)
        let didStartAccess = resolvedURL.startAccessingSecurityScopedResource()
        defer {
            if didStartAccess {
                resolvedURL.stopAccessingSecurityScopedResource()
            }
        }
        // 书签过期时触发刷新重建：仅在存在消费回调时从已解析 URL 重新生成安全书签，
        // 经回调交由调用方持久化。重建在已持有安全作用域前提下进行，确保沙箱内 URL
        // 可被正确书签化；try? 保证重建失败不阻断本次访问（尽力而为）。
        if isStale, let onRefreshed = onBookmarkRefreshed {
            if let refreshed = try? createBookmark(for: resolvedURL) {
                onRefreshed(refreshed)
            }
        }
        return try block(resolvedURL)
    }
}
