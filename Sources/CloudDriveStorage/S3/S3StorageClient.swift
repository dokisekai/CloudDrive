//
//  S3StorageClient.swift
//  CloudDriveCore
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  Amazon S3 及兼容对象存储协议客户端 (支持 AWS S3, MinIO, Cloudflare R2, Wasabi, 阿里云 OSS, 腾讯云 COS 等)
//

import Foundation
import CloudDriveContracts
import CloudDriveSupport
import CryptoKit
import UniformTypeIdentifiers

/// S3 协议存储客户端
public class S3StorageClient: StorageClient {
    public var retryIdentity: String? { StorageConfiguration.s3(config).connectionIdentity }
    public var requiresETagForUpdate: Bool { true }
    public var requiresVerifiedDirectoryDeleteAdmission: Bool { true }
    public var requiresVersionedFileDelete: Bool { true }
    public var supportsManagedFileMovePhases: Bool { true }
    public var supportsProductionVaultTrash: Bool { config.qualifiedProtocol == true }
    public func createManagedMoveWrapperIfAbsent(path: String) async throws {
        guard try await !exists(path: path) else { throw StorageError.serverError(statusCode: 412, message: "Managed move target prefix exists") }
        try await createDirectoryMarker(path: path, exclusive: true)
        guard try await listDirectoryMetadata(path: path).isEmpty else {
            throw StorageError.indeterminateMutation("Managed move target prefix gained entries")
        }
    }
    public var capabilities: StorageCapabilities {
        StorageCapabilities(supportsResumableDownload: true,
                            supportsServerSideMove: false,
                            supportsServerSideCopy: false)
    }
    public let config: S3StorageConfig
    let session: URLSession
    let downloadCoordinator: WebDAVDownloadCoordinator
    let downloadSession: URLSession
    let uploadCoordinator: WebDAVUploadCoordinator
    let uploadSession: URLSession
    
    let isoDateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.timeZone = TimeZone(secondsFromGMT: 0)
        df.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        return df
    }()
    
    let shortDateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.timeZone = TimeZone(secondsFromGMT: 0)
        df.dateFormat = "yyyyMMdd"
        return df
    }()
    
    public init(config: S3StorageConfig, session: URLSession = .shared) {
        self.config = config
        self.session = session
        let downloadCoordinator = WebDAVDownloadCoordinator(allowsRedirects: false)
        self.downloadCoordinator = downloadCoordinator
        self.downloadSession = URLSession(configuration: session.configuration, delegate: downloadCoordinator, delegateQueue: nil)
        let coordinator = WebDAVUploadCoordinator()
        self.uploadCoordinator = coordinator
        self.uploadSession = URLSession(configuration: session.configuration, delegate: coordinator, delegateQueue: nil)
    }
    deinit { uploadSession.invalidateAndCancel(); downloadSession.invalidateAndCancel() }
}
