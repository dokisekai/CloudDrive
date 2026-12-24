//
//  ThumbnailManager.swift
//  CloudDriveCore
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  跨格式缩略图生成与持久化缓存管理器（支持图片、PDF、视频等）
//

import Foundation
import CoreGraphics

/// Compatibility facade for old callers. CloudDrive does not generate or cache
/// thumbnails: Finder and Quick Look handle native previews of available files.
public final class ThumbnailManager {
    public static let shared = ThumbnailManager()
    public static let maxThumbnailCacheSize: Int64 = 0
    public static let maxAutoDownloadSizeForThumbnail: Int64 = 0

    public static let supportedImageExtensions: Set<String> = [
        "jpg", "jpeg", "png", "heic", "heif", "webp", "gif", "bmp", "tiff", "tif", "ico"
    ]
    
    public static let supportedDocumentExtensions: Set<String> = [
        "pdf"
    ]
    
    public static let supportedVideoExtensions: Set<String> = [
        "mp4", "mov", "m4v", "mkv", "avi", "webm", "flv", "wmv", "ts"
    ]
    
    private init() {}

    public static func isSupported(extension ext: String) -> Bool { false }
    public static func isImage(extension ext: String) -> Bool { supportedImageExtensions.contains(ext.lowercased()) }
    public static func isDocument(extension ext: String) -> Bool { supportedDocumentExtensions.contains(ext.lowercased()) }
    public static func isVideo(extension ext: String) -> Bool { supportedVideoExtensions.contains(ext.lowercased()) }

    public func cacheKey(fileId: String, size: CGSize, timestamp: Int64? = nil) -> String {
        let safeId = fileId.replacingOccurrences(of: "/", with: "_")
                           .replacingOccurrences(of: ":", with: "_")
        if let ts = timestamp, ts > 0 {
            return "\(safeId)_\(ts)_\(Int(size.width))x\(Int(size.height)).jpg"
        }
        return "\(safeId)_\(Int(size.width))x\(Int(size.height)).jpg"
    }
    
    public func cachedThumbnailURL(fileId: String, size: CGSize, timestamp: Int64? = nil) -> URL? { nil }
    public func getCachedThumbnailData(fileId: String, size: CGSize, timestamp: Int64? = nil) -> Data? { nil }
    public func generateThumbnail(from localURL: URL, fileId: String, size: CGSize, timestamp: Int64? = nil) -> Data? { nil }
    public func generateImageThumbnail(from fileURL: URL, size: CGSize) -> Data? { nil }
    public func generatePDFThumbnail(from fileURL: URL, size: CGSize) -> Data? { nil }
    public func generateVideoThumbnail(from fileURL: URL, size: CGSize) -> Data? { nil }
    public func saveThumbnailToCache(data: Data, fileId: String, size: CGSize, timestamp: Int64? = nil) {}
    // Keep old files intact. Neither ordinary file operations nor initialization
    // should touch legacy thumbnail data.
    public func invalidate(fileId: String) {}
    public func clearAllCache() {}
    public func currentCacheSize() -> Int64 { 0 }
}
