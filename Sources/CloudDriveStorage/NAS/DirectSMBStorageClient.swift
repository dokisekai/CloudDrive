import Foundation
import Darwin
import CloudDriveContracts

private final class SMBCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    let progress: ((Int64) -> Void)?
    init(progress: ((Int64) -> Void)? = nil) { self.progress = progress }
    func cancel() { lock.lock(); cancelled = true; lock.unlock() }
    func isCancelled() -> Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
}
private typealias SMBCancelCallback = @convention(c) (UnsafeMutableRawPointer?) -> Int32
private typealias SMBProgressCallback = @convention(c) (UnsafeMutableRawPointer?, Int64) -> Void
private typealias SMBExecute = @convention(c) (
    UnsafePointer<CChar>?, Int32, UnsafePointer<CChar>?, UnsafePointer<CChar>?, UnsafePointer<CChar>?, UnsafePointer<CChar>?,
    Int32, UnsafePointer<CChar>?, UnsafePointer<CChar>?, UnsafePointer<CChar>?, Int64,
    UnsafeMutableRawPointer?, SMBCancelCallback?, SMBProgressCallback?
) -> Int32
private final class DirectSMBTransport: @unchecked Sendable {
    let config: SMBStorageConfig
    private let handle: UnsafeMutableRawPointer
    private let execute: SMBExecute
    init(config: SMBStorageConfig, bridgeURL: URL) throws {
        guard !config.host.isEmpty, !config.host.contains("/"), (1...65535).contains(config.port),
              !config.share.isEmpty, !config.share.contains("/"), !config.username.isEmpty, !config.password.isEmpty,
              bridgeURL.isFileURL, bridgeURL.lastPathComponent == "libCloudDriveSMB.dylib",
              let h = dlopen(bridgeURL.path, RTLD_NOW | RTLD_LOCAL) else { throw StorageError.notConfigured }
        guard let symbol = dlsym(h, "cd_smb_execute_progress") else { dlclose(h); throw StorageError.notConfigured }
        self.config = config; self.handle = h; self.execute = unsafeBitCast(symbol, to: SMBExecute.self)
    }
    deinit { dlclose(handle) }
    func perform(_ operation: Int32, path: String, other: String = "", local: URL? = nil, maximum: Int64 = -1, progress: ((Int64) -> Void)? = nil) async throws {
        let cancellation = SMBCancellation(progress: progress)
        try await withTaskCancellationHandler(operation: {
            try Task.checkCancellation()
            let rc = await Task.detached(priority: .utility) { [self] in
                let opaque = Unmanaged.passUnretained(cancellation).toOpaque()
                let callback: SMBCancelCallback = { ptr in
                    guard let ptr else { return 1 }
                    return Unmanaged<SMBCancellation>.fromOpaque(ptr).takeUnretainedValue().isCancelled() ? 1 : 0
                }
                let report: SMBProgressCallback = { ptr, bytes in
                    guard let ptr else { return }
                    Unmanaged<SMBCancellation>.fromOpaque(ptr).takeUnretainedValue().progress?(bytes)
                }
                return config.host.withCString { h in config.share.withCString { share in config.username.withCString { user in
                    config.password.withCString { password in (config.domain ?? "").withCString { domain in path.withCString { p in
                        other.withCString { o in (local?.path ?? "").withCString { l in
                            execute(h, Int32(config.port), share, user, password, domain, operation, p, o, l, maximum, opaque, callback, progress == nil ? nil : report)
                        } }
                    } } }
                } } }
            }.value
            if rc == -ECANCELED { throw CancellationError() }
            try Task.checkCancellation()
            switch rc {
            case 0: return
            case -10001: throw StorageError.authenticationFailed
            case -ENOENT: throw StorageError.serverError(statusCode: 404, message: "SMB object absent")
            case -EEXIST: throw StorageError.serverError(statusCode: 412, message: "SMB object exists")
            case -EACCES, -EPERM: throw StorageError.permissionDenied
            case -ESTALE: throw StorageError.serverError(statusCode: 412, message: "SMB object changed")
            case -ENOTEMPTY: throw StorageError.serverError(statusCode: 409, message: "SMB directory is not empty")
            case -EINVAL, -EFBIG, -ENOTDIR: throw StorageError.invalidOperation
            case -ENOSPC: throw StorageError.serverError(statusCode: 507, message: "SMB storage full")
            default: throw StorageError.networkError("SMB request failed (errno \(-rc))")
            }
        }, onCancel: { cancellation.cancel() })
    }
}

/// Direct SMB2/3 network adapter. No NetFS privileges or mounted volumes.
public final class DirectSMBStorageClient: RemoteFilesystemStorageClient {
    public let config: SMBStorageConfig
    private let transport: DirectSMBTransport
    public init(config: SMBStorageConfig, managedWrites: Bool = false, bridgeURL: URL) throws {
        self.config = config
        transport = try DirectSMBTransport(config: config, bridgeURL: bridgeURL)
        super.init(subpath: config.path, managedWrites: managedWrites, leaseIdentity: StorageConfiguration.smb(config).connectionIdentity)
    }
    override var allowsVerifiedSegmentedDownload: Bool { true }
    override func rawList(_ absolute: String, logicalPath: String) async throws -> [StorageResource] {
        let local = FileManager.default.temporaryDirectory.appendingPathComponent("smb-list-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: local) }
        try await transport.perform(0, path: absolute, local: local, maximum: 16*1024*1024)
        let data = try Data(contentsOf: local)
        guard let text = String(data: data, encoding: .utf8) else { throw StorageError.invalidOperation }
        var output: [StorageResource] = [], names = Set<String>()
        let prefix = logicalPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        for row in text.split(separator: "\n") {
            let fields = row.split(separator: "\t", omittingEmptySubsequences: false)
            guard fields.count == 3, ["D","F"].contains(fields[0]), let size = Int64(fields[1]), size >= 0,
                  fields[2].count % 2 == 0 else { throw StorageError.invalidOperation }
            let hex = String(fields[2])
            var bytes = Data(); var i = hex.startIndex
            while i < hex.endIndex {
                let end = hex.index(i, offsetBy: 2)
                guard let b = UInt8(hex[i..<end], radix: 16) else { throw StorageError.invalidOperation }
                bytes.append(b); i=end
            }
            guard let name=String(data: bytes, encoding: .utf8), !name.isEmpty else { throw StorageError.invalidOperation }
            guard !name.contains("/"), !name.contains("\\"), !name.unicodeScalars.contains(where: {$0.value < 32 || $0.value == 127}),
                  names.insert(name).inserted else { throw StorageError.invalidOperation }
            let full = "/" + (prefix.isEmpty ? "" : prefix + "/") + name
            output.append(StorageResource(path: full, displayName: name, isDirectory: fields[0] == "D", contentLength: size))
        }
        return output
    }
    override func rawRead(_ path: String, _ local: URL, _ maximum: Int64) async throws { try await transport.perform(1, path: path, local: local, maximum: maximum) }
    override func rawReadRange(_ path: String, _ local: URL, _ offset: Int64, _ length: Int64) async throws {
        guard offset >= 0, length > 0, length <= 32*1024*1024, offset <= Int64.max - length else { throw StorageError.invalidOperation }
        try await transport.perform(7, path: path, other: String(offset), local: local, maximum: length)
    }
    override func rawWrite(_ path: String, _ local: URL) async throws { try await transport.perform(2, path: path, local: local) }
    override func rawWriteWithProgress(_ path: String, _ local: URL, _ progress: @escaping (Int64) -> Void) async throws {
        try await transport.perform(2, path: path, local: local, progress: progress)
    }
    override func rawMkdir(_ path: String) async throws { try await transport.perform(3, path: path) }
    override func rawRmdir(_ path: String) async throws { try await transport.perform(4, path: path) }
    override func rawUnlink(_ path: String) async throws { try await transport.perform(5, path: path) }
    override func rawRename(_ from: String, _ to: String, replacing: Bool) async throws { try await transport.perform(6, path: from, other: to, maximum: replacing ? 1 : 0) }
}
