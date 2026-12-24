import Foundation
import CloudDriveContracts

extension FTPStorageClient {
    func ftpURL(absolute: String, directory: Bool) throws -> URL {
        guard config.port > 0, config.port <= 65535, !config.host.isEmpty,
              !config.host.contains("/"), !config.host.contains("@"),
              !config.host.unicodeScalars.contains(where: {$0.value < 32 || $0.value == 127}) else { throw StorageError.invalidOperation }
        var components = URLComponents()
        components.scheme = config.useTLS && transport.implicitTLS ? "ftps" : "ftp"
        components.host = config.host
        components.port = config.port
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        let encoded = absolute.split(separator: "/").map { String($0).addingPercentEncoding(withAllowedCharacters: allowed) ?? "" }.joined(separator: "/")
        // FTP URLs otherwise resolve relative to login directory. A percent-
        // encoded leading slash tells curl to use an absolute server path.
        components.percentEncodedPath = "/%2F" + encoded + (directory && !encoded.isEmpty ? "/" : "")
        guard let url = components.url else { throw StorageError.invalidOperation }
        return url
    }

}
