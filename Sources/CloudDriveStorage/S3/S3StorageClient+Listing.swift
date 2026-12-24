import Foundation
import CloudDriveContracts
import CloudDriveSupport
import CryptoKit
import UniformTypeIdentifiers

extension S3StorageClient {
    // MARK: - StorageClient Implementation
    
    public func exists(path: String) async throws -> Bool {
        let clean = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if clean.isEmpty { _ = try await listDirectory(path: "/"); return true }
        let key = resolveKey(path)
        if key.isEmpty { return true }
        
        if try await remoteFileProbe(path: path) != nil { return true }
        let query = [URLQueryItem(name: "list-type", value: "2"), URLQueryItem(name: "prefix", value: key + "/"), URLQueryItem(name: "delimiter", value: "/"), URLQueryItem(name: "max-keys", value: "1")]
        let (url, host) = try buildURL(key: "", queryItems: query)
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        signRequest(&req, host: host)
        let (data, response) = try await boundedResponse(for: req)
        guard let http = response as? HTTPURLResponse else { throw StorageError.networkError("Invalid S3 listing response") }
        guard http.statusCode == 200 else { throw StorageError.serverError(statusCode: http.statusCode, message: "S3 listing rejected") }
        let page = try parseS3Page(xmlData: data, prefix: key + "/")
        return page.selfMarker || !page.resources.isEmpty || page.isTruncated
    }

    public func listDirectory(path: String) async throws -> [StorageResource] {
        var prefix = resolveKey(path, isDirectory: true)
        if prefix == "/" { prefix = "" }
        
        var allResources: [StorageResource] = []
        var continuationToken: String? = nil
        var seenTokens = Set<String>()
        var seenPaths = Set<String>()
        var pages = 0
        
        repeat {
            try Task.checkCancellation()
            pages += 1
            guard pages <= 1000 else { throw StorageError.invalidOperation }
            var queryItems = [
                URLQueryItem(name: "list-type", value: "2"),
                URLQueryItem(name: "delimiter", value: "/")
            ]
            if !prefix.isEmpty {
                queryItems.append(URLQueryItem(name: "prefix", value: prefix))
            }
            if let token = continuationToken, !token.isEmpty {
                queryItems.append(URLQueryItem(name: "continuation-token", value: token))
            }
            
            let (url, host) = try buildURL(key: "", queryItems: queryItems)
            var req = URLRequest(url: url)
            req.httpMethod = "GET"
            signRequest(&req, host: host)
            
            let (data, resp) = try await boundedResponse(for: req)
            guard let http = resp as? HTTPURLResponse else {
                throw StorageError.networkError("Invalid response")
            }
            guard (200...299).contains(http.statusCode) else {
                let msg = String(data: data, encoding: .utf8) ?? "HTTP \(http.statusCode)"
                throw StorageError.serverError(statusCode: http.statusCode, message: msg)
            }
            
            let page = try parseS3Page(xmlData: data, prefix: prefix)
            for resource in page.resources {
                guard allResources.count < 100_000, seenPaths.insert(resource.path).inserted else { throw StorageError.serverError(statusCode: 502, message: "S3 ambiguous listing") }
                allResources.append(resource)
            }
            
            if page.isTruncated {
                guard let next = page.nextContinuationToken, !next.isEmpty, seenTokens.insert(next).inserted else {
                    throw StorageError.serverError(statusCode: 502, message: "S3 truncated listing missing unique continuation token")
                }
                continuationToken = next
            } else {
                continuationToken = nil
            }
        } while continuationToken != nil
        
        return allResources
    }
}
