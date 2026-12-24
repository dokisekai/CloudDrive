//
//  WebDAVStorageClient.swift
//  CloudDriveCore
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  WebDAV 协议存储客户端
//

import Foundation
import CloudDriveContracts
import CloudDriveSupport

/// WebDAV 存储客户端实现
public class WebDAVStorageClient: StorageClient {
    public var capabilities: StorageCapabilities {
        StorageCapabilities(
            supportsResumableDownload: true,
            supportsResumableUpload: false,
            supportsFastUpload: false,
            supportsServerSideMove: true,
            supportsServerSideCopy: true,
            maxUploadFileSize: nil,
            preferredSliceSize: nil
        )
    }
    
    public var retryIdentity: String? { guard let url = webDAVClient.baseURL else { return nil }; return StorageConfiguration.webdav(WebDAVStorageConfig(baseURL:url.absoluteString,username:webDAVClient.credentials?.user ?? "",password:"")).connectionIdentity }
    public func legacyAbsolutePathAmbiguous(_ path: String) -> Bool {
        guard let root = webDAVClient.baseURL?.path.trimmingCharacters(in: CharacterSet(charactersIn:"/")), !root.isEmpty else { return false }
        let logical = path.trimmingCharacters(in: CharacterSet(charactersIn:"/"))
        return logical == root || logical.hasPrefix(root + "/")
    }
    public var requiresETagForUpdate: Bool { true }
    public var requiresVerifiedDirectoryDeleteAdmission: Bool { true }
    public var supportsManagedFileMovePhases: Bool { true }
    public var supportsProductionVaultTrash: Bool { true }
    public func createManagedMoveWrapperIfAbsent(path: String) async throws {
        try await mapErrors("Exclusive WebDAV wrapper creation failed") {
            try await webDAVClient.createDirectoryExclusively(path: path)
        }
    }
    public let webDAVClient: WebDAVClient
    
    public init(webDAVClient: WebDAVClient) {
        self.webDAVClient = webDAVClient
    }
    
    public convenience init(config: WebDAVStorageConfig) {
        let baseURL = URL(string: config.baseURL) ?? URL(string: "http://localhost")!
        let client = WebDAVClient(baseURL: baseURL, username: config.username, password: config.password)
        self.init(webDAVClient: client)
    }
    
    private func mapWebDAVError(_ error: WebDAVError, context: String) -> StorageError {
        switch error {
        case .notConfigured:
            return .notConfigured
        case .invalidResponse:
            return .networkError("Invalid WebDAV response")
        case .serverError(let code):
            let message = code == 412 ? "Precondition Failed: remote resource changed or already exists" : context
            return .serverError(statusCode: code, message: message)
        case .parseError:
            return .networkError("Failed to parse WebDAV response")
        case .authenticationFailed:
            return .authenticationFailed
        case .fileNotFound:
            return .notFound
        case .notConnectedToInternet:
            return .networkError("Not connected to internet")
        case .timeout:
            return .networkError("Request timed out")
        case .invalidPath:
            return .invalidOperation
        }
    }

    private func mapErrors<T>(_ context: String, _ operation: () async throws -> T) async throws -> T {
        do {
            return try await operation()
        } catch let error as WebDAVError {
            throw mapWebDAVError(error, context: context)
        }
    }

    public func exists(path: String) async throws -> Bool {
        return try await mapErrors("WebDAV exists check failed") {
            try await webDAVClient.exists(path: path)
        }
    }
    
    public func listDirectory(path: String) async throws -> [StorageResource] {
        let webDAVResources = try await mapErrors("WebDAV listDirectory failed") {
            try await webDAVClient.listDirectory(path: path)
        }
        return webDAVResources.map { resource in
            StorageResource(
                path: resource.path,
                displayName: resource.displayName,
                isDirectory: resource.isDirectory,
                contentLength: resource.contentLength,
                contentType: resource.contentType,
                creationDate: resource.creationDate,
                lastModified: resource.lastModified,
                etag: resource.etag
            )
        }
    }

    /// Exact-path Depth: 0 avoids selecting a same-named sibling from a parent listing.
    public func currentResource(path: String) async throws -> StorageResource? {
        guard let resource = try await mapErrors("WebDAV resource lookup failed", {
            try await webDAVClient.resource(path: path)
        }) else { return nil }
        return StorageResource(
            path: resource.path,
            displayName: resource.displayName,
            isDirectory: resource.isDirectory,
            contentLength: resource.contentLength,
            contentType: resource.contentType,
            creationDate: resource.creationDate,
            lastModified: resource.lastModified,
            etag: resource.etag
        )
    }

    public func remoteFileProbe(path: String) async throws -> (size: Int64, etag: String?)? {
        guard let item = try await currentResource(path: path), !item.isDirectory else { return nil }
        return (item.contentLength, item.etag)
    }

    public func verifyUploadedContent(localURL: URL, remotePath: String) async throws -> String? {
        return try await mapErrors("WebDAV upload verification failed") {
            try await webDAVClient.verifyUploadedContent(localURL: localURL, remotePath: remotePath)
        }
    }
    
    public func downloadFile(path: String, to destinationURL: URL, progress: @escaping (Double) -> Void) async throws {
        try await mapErrors("WebDAV download failed") {
            try await webDAVClient.downloadFile(path: path, to: destinationURL, progress: progress)
        }
    }
    
    public func uploadFile(localURL: URL, to remotePath: String, progress: @escaping (Double) -> Void) async throws {
        try await mapErrors("WebDAV upload failed") {
            try await webDAVClient.uploadFile(localURL: localURL, to: remotePath, progress: progress)
        }
    }

    @discardableResult
    public func uploadFile(localURL: URL, to remotePath: String, expectedETag: String?, progress: @escaping (Double) -> Void) async throws -> String? {
        return try await mapErrors("WebDAV upload failed") {
            try await webDAVClient.uploadFile(localURL: localURL, to: remotePath, expectedETag: expectedETag, progress: progress)
        }
    }

    @discardableResult
    public func uploadFile(localURL: URL, to remotePath: String, mode: StorageWriteMode, progress: @escaping (Double) -> Void) async throws -> String? {
        return try await mapErrors("WebDAV upload failed") {
            try await webDAVClient.uploadFile(localURL: localURL, to: remotePath, mode: mode, progress: progress)
        }
    }

    @discardableResult
    public func downloadFile(path: String, to destinationURL: URL, expectedETag: String?, progress: @escaping (Double) -> Void) async throws -> String? {
        return try await mapErrors("WebDAV download failed") {
            try await webDAVClient.downloadFile(path: path, to: destinationURL, expectedETag: expectedETag, progress: progress)
        }
    }

    public func downloadFile(path: String, to destinationURL: URL, expectedETag: String?, maximumBytes: Int64, progress: @escaping (Double) -> Void) async throws -> String? {
        return try await mapErrors("WebDAV verification download failed") {
            try await webDAVClient.downloadFile(path: path, to: destinationURL, expectedETag: expectedETag, maximumBytes: maximumBytes, progress: progress)
        }
    }

    public func downloadRange(path: String, range: ClosedRange<Int64>) async throws -> Data {
        try await downloadRange(path: path, range: range, expectedETag: nil)
    }

    public func downloadRange(path: String, range: ClosedRange<Int64>, expectedETag: String?) async throws -> Data {
        return try await mapErrors("WebDAV range download failed") {
            try await webDAVClient.downloadRange(path: path, range: range, expectedETag: expectedETag)
        }
    }
    
    public func createDirectory(path: String) async throws {
        try await mapErrors("WebDAV createDirectory failed") {
            try await webDAVClient.createDirectory(path: path)
        }
    }
    
    /// A collection ETag is optional. When unavailable, move the candidate
    /// empty wrapper to an isolated transaction location without overwrite,
    /// inspect it there, and never recursively delete unexpected contents.
    public func prepareDirectoryPointerMove(from source: String, to destination: String, expectedETag: String,
                                            transactionPath: String) async throws {
        // Qualify the external cleanup namespace before changing either link.
        try await createDirectory(path: (transactionPath as NSString).deletingLastPathComponent)
    }

    public func removeEmptyDirectory(path: String, stagingPath: String) async throws {
        let stageParent = (stagingPath as NSString).deletingLastPathComponent
        if try await exists(path: stagingPath) {
            guard try await listDirectoryMetadata(path: stagingPath).isEmpty else {
                if try await !exists(path: path) {
                    try await move(from: stagingPath, to: path)
                }
                throw StorageError.indeterminateMutation("Directory cleanup encountered concurrent contents; retained")
            }
            try await delete(path: stagingPath)
        }
        guard try await exists(path: path) else { return }
        guard try await listDirectoryMetadata(path: path).isEmpty else {
            throw StorageError.serverError(statusCode: 409, message: "Directory wrapper is not empty")
        }
        try await createDirectory(path: stageParent)
        try await move(from: path, to: stagingPath)
        guard try await listDirectoryMetadata(path: stagingPath).isEmpty else {
            if try await !exists(path: path) { try await move(from: stagingPath, to: path) }
            throw StorageError.indeterminateMutation("Directory cleanup retained unexpected contents")
        }
        try await delete(path: stagingPath)
    }

    public func delete(path: String) async throws {
        try await mapErrors("WebDAV delete failed") {
            try await webDAVClient.delete(path: path)
        }
    }

    public func delete(path: String, expectedETag: String?) async throws {
        try await mapErrors("WebDAV conditional delete failed") {
            try await webDAVClient.delete(path: path, expectedETag: expectedETag)
        }
    }
    
    public func move(from sourcePath: String, to destinationPath: String) async throws {
        try await mapErrors("WebDAV move failed") {
            try await webDAVClient.move(from: sourcePath, to: destinationPath)
        }
    }

    public func moveWithRevision(from sourcePath: String, to destinationPath: String, expectedETag: String?) async throws -> String? {
        return try await mapErrors("WebDAV move failed") {
            try await webDAVClient.moveWithRevision(from: sourcePath, to: destinationPath, expectedETag: expectedETag)
        }
    }

    public func move(from sourcePath: String, to destinationPath: String, expectedETag: String?) async throws {
        try await mapErrors("WebDAV move failed") {
            try await webDAVClient.move(from: sourcePath, to: destinationPath, expectedETag: expectedETag)
        }
    }
    
    public func copy(from sourcePath: String, to destinationPath: String) async throws {
        try await mapErrors("WebDAV copy failed") {
            try await webDAVClient.copy(from: sourcePath, to: destinationPath)
        }
    }

    public func copy(from sourcePath: String, to destinationPath: String, expectedETag: String?) async throws -> String? {
        return try await mapErrors("WebDAV copy failed") {
            try await webDAVClient.copy(from: sourcePath, to: destinationPath, expectedETag: expectedETag)
        }
    }
    
    public func testConnection() async throws -> Bool {
        return try await mapErrors("WebDAV connection test failed") {
            try await webDAVClient.testConnection()
        }
    }
}

/// 保持向后兼容的适配器别名
public typealias WebDAVStorageAdapter = WebDAVStorageClient
