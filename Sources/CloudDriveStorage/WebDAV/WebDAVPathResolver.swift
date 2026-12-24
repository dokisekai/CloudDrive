import Foundation
import CloudDriveContracts
import CloudDriveSupport

enum WebDAVPathResolver {
    static func buildURL(for path: String, baseURL: URL?) throws -> URL {
        guard let baseURL = baseURL else {
            throw WebDAVError.notConfigured
        }
        guard ["http", "https"].contains(baseURL.scheme?.lowercased() ?? ""),
              baseURL.host != nil, baseURL.user == nil, baseURL.password == nil,
              baseURL.query == nil, baseURL.fragment == nil,
              !path.contains("\\"), !path.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) else { throw WebDAVError.invalidPath }
        let rootPath = baseURL.path
        guard !rootPath.contains("\\"), !rootPath.unicodeScalars.contains(where: { $0.value < 32 }),
              !rootPath.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }),
              !(URLComponents(url: baseURL, resolvingAgainstBaseURL: false)?.percentEncodedPath.lowercased().contains("%2f") ?? true),
              !(URLComponents(url: baseURL, resolvingAgainstBaseURL: false)?.percentEncodedPath.lowercased().contains("%5c") ?? true) else { throw WebDAVError.invalidPath }
        var cleanPath = path
        while cleanPath.hasPrefix("/") {
            cleanPath.removeFirst()
        }
        while cleanPath.hasSuffix("/") {
            cleanPath.removeLast()
        }
        if cleanPath.isEmpty {
            return baseURL
        }
        
        // Protocol paths are always relative to the configured collection.
        // Server hrefs are parsed separately. Never infer whether a caller
        // intended an absolute URL by comparing its path to the root prefix.
        let components = cleanPath.split(separator: "/").map(String.init)
        var resultURL = baseURL
        for comp in components {
            guard comp != "..", comp != "." else {
                throw WebDAVError.invalidPath
            }
            resultURL = resultURL.appendingPathComponent(comp)
        }
        return resultURL
    }
    
}
