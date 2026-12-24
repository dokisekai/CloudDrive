//
//  FileProviderExtension+Thumbnailing.swift
//  CloudDriveFileProvider
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  File Provider 缩略图生成与流式提供扩展
//

import Foundation
import FileProvider

extension FileProviderExtension {
    // Compatibility only. The extension no longer advertises
    // NSFileProviderThumbnailing; macOS owns native previews.
    func fetchThumbnails(
        for itemIdentifiers: [NSFileProviderItemIdentifier],
        requestedSize size: CGSize,
        perThumbnailCompletionHandler: @escaping (NSFileProviderItemIdentifier, Data?, Error?) -> Void,
        completionHandler: @escaping (Error?) -> Void
    ) -> Progress {
        let progress = Progress(totalUnitCount: Int64(itemIdentifiers.count))
        for identifier in itemIdentifiers {
            perThumbnailCompletionHandler(identifier, nil, nil)
            progress.completedUnitCount += 1
        }
        completionHandler(nil)
        return progress
    }
}
