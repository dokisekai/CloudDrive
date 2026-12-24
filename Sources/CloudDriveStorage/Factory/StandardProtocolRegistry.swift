import Foundation
import CloudDriveContracts

/// A protocol-neutral registry used by qualification tests and later production
/// activation. This is separate from the release gate and has no fallback to local files.
public enum StandardProtocolRegistry {
    public static func qualifiedClient(configuration: StorageConfiguration, bridgeURL: URL? = nil, smbBridgeURL: URL? = nil, fixtureCA: String? = nil, session: URLSession = .shared) throws -> any StorageClient {
        guard configuration.isExplicitlyQualified else { throw StorageError.notSupported("Connection requires explicit protocol activation and qualified namespace") }
        switch configuration {
        case .webdav(let c): return WebDAVStorageClient(config: c)
        case .s3(let c): return S3StorageClient(config: c, session: session)
        case .smb(let c):
            guard let smbBridgeURL else { throw StorageError.notSupported("Qualified bundled SMB runtime unavailable") }
            return try DirectSMBStorageClient(config: c, managedWrites: c.cooperatingNamespace == true, bridgeURL: smbBridgeURL)
        case .ftp(let c): return FTPStorageClient(config: c, managedWrites: c.cooperatingNamespace == true, implicitTLS: c.implicitTLS == true, caFile: fixtureCA)
        case .nfs(let c):
            guard let bridgeURL else { throw StorageError.notSupported("Qualified bundled NFS runtime unavailable") }
            return try DirectNFSStorageClient(host: c.host, export: c.export, version: c.version, port: c.port, mountPort: c.mountPort,
                uid: c.uid, gid: c.gid, subpath: c.path, managedWrites: c.cooperatingNamespace == true, bridgeURL: bridgeURL)
        default: throw StorageError.notSupported("Non-standard storage protocol disabled")
        }
    }
}
