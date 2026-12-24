import Foundation
import CloudDriveContracts
import CloudDriveSupport
import NetFS
import UniformTypeIdentifiers
import CryptoKit

extension MountedStorageClient {
    // MARK: - StorageClient Implementation
    
    public func exists(path: String) async throws -> Bool {
        let url = try resolveMountURL(for: path)
        return try NASFileTransaction.statItem(url) != nil
    }
    public func listDirectory(path: String) async throws -> [StorageResource] {
        try await listDirectory(path: path, includePhysicalArtifacts: false)
    }
    public func listDirectoryPhysicalMetadata(path: String) async throws -> [StorageResource] {
        try await listDirectory(path: path, includePhysicalArtifacts: true)
    }
    private func listDirectory(path: String, includePhysicalArtifacts: Bool) async throws -> [StorageResource] {
        let url = try resolveMountURL(for: path)
        guard let info = try NASFileTransaction.statItem(url) else { throw StorageError.notFound }
        guard NASFileTransaction.isDirectory(info) else { throw StorageError.invalidOperation }
        
        let contents = try fileManager.contentsOfDirectory(at: url, includingPropertiesForKeys: [
            .nameKey,
            .isDirectoryKey,
            .fileSizeKey,
            .contentTypeKey,
            .creationDateKey,
            .contentModificationDateKey
        ])
        
        var resources: [StorageResource] = []
        let cleanPath = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let prefix = cleanPath.isEmpty ? "" : "/\(cleanPath)"
        
        for item in contents {
            if !includePhysicalArtifacts && NASFileTransaction.isReserved(item.lastPathComponent) { continue }
            guard try NASFileTransaction.statItem(item) != nil else { throw StorageError.serverError(statusCode: 409, message: "Mounted storage listing changed") }
            let values = try item.resourceValues(forKeys: [
                .nameKey,
                .isDirectoryKey,
                .fileSizeKey,
                .contentTypeKey,
                .creationDateKey,
                .contentModificationDateKey
            ])
            let isDir = values.isDirectory ?? false
            let name = values.name ?? item.lastPathComponent
            let itemVFSPath = "\(prefix)/\(name)"
            let size = isDir ? 0 : Int64(values.fileSize ?? 0)
            let etag = (isDir || includePhysicalArtifacts) ? nil : try makeETag(for: item)
            
            resources.append(StorageResource(
                path: itemVFSPath,
                displayName: name,
                isDirectory: isDir,
                contentLength: size,
                contentType: values.contentType?.identifier,
                creationDate: values.creationDate,
                lastModified: values.contentModificationDate,
                etag: etag
            ))
        }
        return resources
    }
}
