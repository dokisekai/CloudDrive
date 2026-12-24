import Foundation
import Security
import CloudDriveContracts
import CloudDriveCurl

private final class FTPTransferControl: @unchecked Sendable {
    let pointer: OpaquePointer
    let progress: ((Int64) -> Void)?
    init(progress: ((Int64) -> Void)? = nil) throws {
        guard let pointer = cd_curl_control_create() else { throw StorageError.notConfigured }
        self.pointer = pointer
        self.progress = progress
    }
    deinit { cd_curl_control_free(pointer) }
    func cancel() { cd_curl_control_cancel(pointer) }
}

/// Uses OS libcurl for both FTP and explicit/implicit FTPS. No shell or URL
/// credentials, no certificate bypass, passive address restricted to peer.
struct CurlFTPTransport: Sendable {
    enum Operation: Int32, Sendable { case download = 0, upload = 1, listing = 2, quote = 3 }
    let config: FTPStorageConfig
    let implicitTLS: Bool
    let caFile: String?

    func perform(url: URL, operation: Operation, local: URL? = nil, command1: String? = nil,
                 command2: String? = nil, maximumBytes: Int64 = -1,
                 range: Range<Int64>? = nil, uploadProgress: ((Int64) -> Void)? = nil) async throws -> CDFTPResult {
        // Use only this connection's explicitly supplied public certificate.
        // The normal libcurl hostname and certificate checks remain enabled.
        // Do not install a global trust root or set SSL_VERIFYPEER=0.
        var temporaryCA: URL?
        if let pem = config.tlsCAPEM, !pem.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard config.useTLS, caFile == nil, pem.utf8.count <= 64 * 1024 else { throw StorageError.invalidOperation }
            let start = "-----BEGIN CERTIFICATE-----", end = "-----END CERTIFICATE-----"
            let trimmed = pem.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix(start), trimmed.hasSuffix(end) else { throw StorageError.invalidOperation }
            let body = trimmed.dropFirst(start.count).dropLast(end.count).filter { !$0.isWhitespace }
            guard !body.contains("-"), let der = Data(base64Encoded: String(body)),
                  SecCertificateCreateWithData(nil, der as CFData) != nil else { throw StorageError.invalidOperation }
            let path = FileManager.default.temporaryDirectory.appendingPathComponent("ftps-connection-ca-" + UUID().uuidString + ".pem")
            try Data((trimmed + "\n").utf8).write(to: path, options: .withoutOverwriting)
            temporaryCA = path
        }
        defer { if let temporaryCA { try? FileManager.default.removeItem(at: temporaryCA) } }
        let effectiveCA = temporaryCA?.path ?? caFile
        let control = try FTPTransferControl(progress: uploadProgress)
        if operation == .upload, uploadProgress != nil {
            cd_curl_control_set_upload_progress(control.pointer, Unmanaged.passUnretained(control).toOpaque()) { ptr, bytes in
                guard let ptr else { return }
                Unmanaged<FTPTransferControl>.fromOpaque(ptr).takeUnretainedValue().progress?(bytes)
            }
        }
        return try await withTaskCancellationHandler(operation: {
            try Task.checkCancellation()
            let result = await Task.detached(priority: .utility) {
                if let range {
                    return cd_ftp_read_range(url.absoluteString, config.username, config.password,
                        local?.path, effectiveCA, config.useTLS ? 1 : 0,
                        range.lowerBound, range.upperBound - range.lowerBound, control.pointer)
                }
                return cd_ftp_perform(url.absoluteString, config.username, config.password,
                    local?.path, command1, command2, effectiveCA, operation.rawValue,
                    config.useTLS ? 1 : 0, maximumBytes, control.pointer)
            }.value
            if Task.isCancelled, range != nil, result.code == 0, let local {
                // The native range writer created this unique file; a cancellation
                // racing native completion must not leave a usable stage.
                try? FileManager.default.removeItem(at: local)
            }
            try Task.checkCancellation()
            if result.code == 0 { return result }
            if range != nil && cd_ftp_rest_unsupported(result) != 0 {
                throw StorageError.notSupported("FTP server does not support binary REST")
            }
            if range != nil && [421, 425, 426].contains(result.response) {
                // The data/control channel was unavailable or interrupted.
                // The shared pinned assembler can retry only this segment.
                throw StorageError.networkError("FTP data channel interrupted (status \(result.response))")
            }
            if result.response == 530 { throw StorageError.authenticationFailed }
            if result.response >= 400 {
                throw StorageError.serverError(statusCode: Int(result.response), message: "FTP server rejected request (curl \(result.code))")
            }
            throw StorageError.networkError("FTP transport: " + String(cString: cd_curl_error(result.code)))
        }, onCancel: { control.cancel() })
    }
}
