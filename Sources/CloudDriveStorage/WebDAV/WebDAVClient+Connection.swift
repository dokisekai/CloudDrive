import Foundation
import CloudDriveContracts
import CloudDriveSupport

extension WebDAVClient {
    public func testConnection() async throws -> Bool {
        let baseURL = try buildURL(for: "/")
        
        logDebug(.webdav, "Testing connection")
        
        // 使用 PROPFIND 测试根目录访问
        var request = URLRequest(url: baseURL)
        request.httpMethod = "PROPFIND"
        request.setValue("0", forHTTPHeaderField: "Depth")
        request.setValue("application/xml", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 10 // 10秒超时
        
        // 添加认证
        addAuthentication(to: &request)
        
        do {
            let (_, response) = try await WebDAVRetryPolicy.perform { try await boundedResponse(for: request) }
            
            guard let httpResponse = response as? HTTPURLResponse else {
                logWarning(.webdav, "Connection test invalid response")
                throw WebDAVError.invalidResponse
            }
            
            logDebug(.webdav, "Connection test HTTP \(httpResponse.statusCode)")
            
            // 检查状态码
            switch httpResponse.statusCode {
            case 200...299:
                logDebug(.webdav, "Connection test succeeded")
                return true
            case 401, 403:
                logWarning(.webdav, "Connection test authentication failed: HTTP \(httpResponse.statusCode)")
                throw WebDAVError.authenticationFailed
            case 404:
                logWarning(.webdav, "Connection test endpoint not found (404)")
                throw WebDAVError.serverError(404)
            default:
                logWarning(.webdav, "Connection test server error: HTTP \(httpResponse.statusCode)")
                throw WebDAVError.serverError(httpResponse.statusCode)
            }
        } catch let error as WebDAVError {
            throw error
        } catch {
            logWarning(.webdav, "Connection test failed: \((error as NSError).domain) code=\((error as NSError).code)")
            throw WebDAVError.serverError(-1)
        }
    }
}
