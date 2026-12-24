import Foundation
import CloudDriveContracts

/// Candidate FTP/FTPS adapter using native libcurl data and control channels.
/// Write access is restricted to a qualified CloudDrive-only namespace.
public final class FTPStorageClient: RemoteFilesystemStorageClient {
    public let config: FTPStorageConfig
    let transport: CurlFTPTransport
    public init(config: FTPStorageConfig, session: URLSession = .shared, managedWrites: Bool = false,
                implicitTLS: Bool = false, caFile: String? = nil) {
        self.config = config
        self.transport = CurlFTPTransport(config: config, implicitTLS: implicitTLS, caFile: caFile)
        super.init(subpath: config.path, managedWrites: managedWrites, leaseIdentity: StorageConfiguration.ftp(config).connectionIdentity)
    }
    override var allowsVerifiedSegmentedDownload: Bool { true }
    override func rawList(_ absolute: String, logicalPath: String) async throws -> [StorageResource] {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ftp-list-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tmp) }
        _ = try await transport.perform(url: ftpURL(absolute: absolute, directory: true), operation: .listing, local: tmp, maximumBytes: 16*1024*1024)
        let bytes = try Data(contentsOf: tmp)
        guard let listing = String(data: bytes, encoding: .utf8) else { throw StorageError.invalidOperation }
        return try parseMLSD(listing, basePath: logicalPath)
    }



    override func rawRead(_ path: String, _ local: URL, _ maximum: Int64) async throws {
        _ = try await transport.perform(url: ftpURL(absolute: path, directory: false), operation: .download, local: local, maximumBytes: maximum)
    }
    override func rawReadRange(_ path: String, _ local: URL, _ offset: Int64, _ length: Int64) async throws {
        guard offset >= 0, length > 0, offset <= Int64.max - length else { throw StorageError.invalidOperation }
        let result = try await transport.perform(url: ftpURL(absolute: path, directory: false),
            operation: .download, local: local, maximumBytes: length, range: offset..<(offset + length))
        guard result.bytes == length else { throw StorageError.serverError(statusCode: 412, message: "FTP range response length mismatch") }
    }
    override func rawWrite(_ path: String, _ local: URL) async throws {
        _ = try await transport.perform(url: ftpURL(absolute: path, directory: false), operation: .upload, local: local)
    }
    override func rawWriteWithProgress(_ path: String, _ local: URL, _ progress: @escaping (Int64) -> Void) async throws {
        _ = try await transport.perform(url: ftpURL(absolute: path, directory: false), operation: .upload, local: local, uploadProgress: progress)
    }
    override func rawMkdir(_ path: String) async throws { try await quote("MKD " + path) }
    override func rawRmdir(_ path: String) async throws { try await quote("RMD " + path) }
    override func rawUnlink(_ path: String) async throws { try await quote("DELE " + path) }
    override func rawRename(_ from: String, _ to: String, replacing: Bool) async throws { try await quote("RNFR " + from, "RNTO " + to) }
    override func isDuplicateDirectory(_ error: StorageError) -> Bool { error.statusCode == 550 || error.statusCode == 521 }
    override func isPossiblyMissing(_ error: StorageError) -> Bool { error.statusCode == 550 }
}
