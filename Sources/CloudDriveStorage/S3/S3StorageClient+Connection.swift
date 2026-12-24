import Foundation
import CloudDriveContracts
extension S3StorageClient {
    public func testConnection() async throws -> Bool {
        let prefix = resolveKey("/", isDirectory: true)
        let query = [URLQueryItem(name: "list-type", value: "2"), URLQueryItem(name: "prefix", value: prefix), URLQueryItem(name: "delimiter", value: "/"), URLQueryItem(name: "max-keys", value: "1")]
        let (url, host) = try buildURL(key: "", queryItems: query)
        var req = URLRequest(url: url); req.httpMethod = "GET"; signRequest(&req, host: host)
        let (data, response) = try await boundedResponse(for: req)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else { return false }
        _ = try parseS3Page(xmlData: data, prefix: prefix)
        return true
    }
}
