import Foundation
import CloudDriveContracts
import CloudDriveSupport
import CryptoKit
import UniformTypeIdentifiers

extension S3StorageClient {
    // MARK: - Key & URL Resolution
    
    /// 将 VFS 逻辑路径转换为 S3 Key
    func resolveKey(_ path: String, isDirectory: Bool = false) -> String {
        var clean = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let prefixClean = config.rootPrefix.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        // The production form's default "/" is the bucket root. Test the
        // normalized prefix, not the raw string, to avoid generating "/key".
        if !prefixClean.isEmpty {
            if clean.isEmpty {
                clean = prefixClean
            } else {
                clean = "\(prefixClean)/\(clean)"
            }
        }
        if isDirectory && !clean.isEmpty && !clean.hasSuffix("/") {
            clean += "/"
        }
        return clean
    }
    
    /// 构造请求 URL (支持 Path-Style 与 Virtual-Hosted Style)
    func buildURL(key: String, queryItems: [URLQueryItem] = []) throws -> (URL, String) {
        var endpointStr = config.endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        if !endpointStr.hasPrefix("http://") && !endpointStr.hasPrefix("https://") {
            endpointStr = "https://\(endpointStr)"
        }
        guard let base = URL(string: endpointStr), let components=URLComponents(url:base,resolvingAgainstBaseURL:false),
              ["http","https"].contains(components.scheme?.lowercased() ?? ""), components.host?.isEmpty == false,
              components.user == nil, components.password == nil, components.query == nil, components.fragment == nil,
              components.path.isEmpty || components.path == "/" else {
            throw StorageError.invalidOperation
        }
        
        let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        func encode(_ component: String) -> String { component.addingPercentEncoding(withAllowedCharacters: unreserved) ?? "" }
        guard !key.split(separator: "/", omittingEmptySubsequences: false).contains(where: { $0 == "." || $0 == ".." }),
              !key.contains("\\"), !key.unicodeScalars.contains(where: {$0.value < 32 || $0.value == 127}) else { throw StorageError.invalidOperation }
        let escapedKey = key.split(separator: "/", omittingEmptySubsequences: false).map { encode(String($0)) }.joined(separator: "/")
        let host: String
        let path: String
        let scheme = base.scheme ?? "https"
        let portPart = base.port != nil ? ":\(base.port!)" : ""
        
        if config.usePathStyle || base.host == "localhost" || (base.host?.contains("127.0.0.1") == true) {
            // Path-style: http://endpoint:port/bucket/key
            host = "\(base.host ?? "")\(portPart)"
            let encodedBucket = encode(config.bucket)
            let encodedKey = escapedKey
            path = encodedKey.isEmpty ? "/\(encodedBucket)" : "/\(encodedBucket)/\(encodedKey)"
        } else {
            // Virtual-hosted style: http://bucket.endpoint:port/key
            host = "\(config.bucket).\(base.host ?? "")\(portPart)"
            let encodedKey = escapedKey
            path = encodedKey.isEmpty ? "/" : (encodedKey.hasPrefix("/") ? encodedKey : "/\(encodedKey)")
        }
        
        var comp = URLComponents()
        comp.scheme = scheme
        comp.host = base.host
        comp.port = base.port
        if !config.usePathStyle && base.host != "localhost" && (base.host?.contains("127.0.0.1") != true) {
            comp.host = "\(config.bucket).\(base.host ?? "")"
        }
        comp.percentEncodedPath = path
        if !queryItems.isEmpty {
            let encoded = queryItems.map { (encode($0.name), encode($0.value ?? "")) }
            comp.percentEncodedQuery = encoded.sorted { lhs, rhs in
                lhs.0 == rhs.0 ? lhs.1 < rhs.1 : lhs.0 < rhs.0
            }.map { $0.0 + "=" + $0.1 }.joined(separator: "&")
        }
        
        guard let url = comp.url else {
            throw StorageError.invalidOperation
        }
        return (url, host)
    }
}
