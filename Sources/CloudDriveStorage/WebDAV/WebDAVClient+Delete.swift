import Foundation
import CloudDriveContracts
import CloudDriveSupport

extension WebDAVClient {
    public func delete(path: String) async throws {
        try await delete(path: path, expectedETag: nil)
    }

    /// 删除文件或目录（DELETE，支持版本约束）
    public func delete(path: String, expectedETag: String?) async throws {

        logDebug(.webdav, "DELETE started")



        guard baseURL != nil else {
            logWarning(.webdav, "DELETE client not configured")
            throw WebDAVError.notConfigured
        }

        let url = try mutationURL(for: path)


        var request = URLRequest(url: url)
        request.httpMethod = "DELETE"
        request.timeoutInterval = 30  // 30秒超时

        // 添加认证
        addAuthentication(to: &request)

        if let expectedETag = expectedETag {
            request.setValue(try WebDAVEntityTag.strong(expectedETag), forHTTPHeaderField: "If-Match")
        }



        // Destructive mutations do NOT use WebDAVRetryPolicy.perform; a dropped response
        // must not cause a second blind deletion against a recreated resource.
        let data: Data
        let response: URLResponse
        do { (data, response) = try await boundedResponse(for: request) }
        catch {
            if expectedETag == nil { throw StorageError.indeterminateMutation("DELETE response unavailable: " + error.localizedDescription) }
            throw error
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            logWarning(.webdav, "DELETE invalid response")
            if expectedETag == nil { throw StorageError.indeterminateMutation("DELETE returned no HTTP response") }
            throw WebDAVError.invalidResponse
        }

        logDebug(.webdav, "DELETE HTTP \(httpResponse.statusCode)")

        if httpResponse.statusCode == 404 {
            logDebug(.webdav, "DELETE target absent (404)")

            return
        }

        if httpResponse.statusCode == 412 {
            throw StorageError.serverError(statusCode: 412, message: "Precondition Failed: remote resource version does not match delete baseline")
        }

        do { try WebDAVMutationResponseValidator.validate(statusCode: httpResponse.statusCode, data: data) }
        catch {
            if expectedETag == nil { throw StorageError.indeterminateMutation("Collection DELETE may have partially completed: " + error.localizedDescription) }
            throw error
        }
        if expectedETag == nil, httpResponse.statusCode >= 500 {
            throw StorageError.indeterminateMutation("DELETE returned HTTP \(httpResponse.statusCode); its remote effect is unknown")
        }

        guard (200...299).contains(httpResponse.statusCode) else {
            logWarning(.webdav, "DELETE failed: HTTP \(httpResponse.statusCode)")

            throw WebDAVError.serverError(httpResponse.statusCode)
        }

        logDebug(.webdav, "DELETE succeeded")

    }

    /// Move/rename (MOVE)
}
