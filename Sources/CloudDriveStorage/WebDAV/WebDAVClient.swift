import Foundation
import CloudDriveContracts
import CloudDriveSupport

public class WebDAVClient {
    public static let shared = WebDAVClient()
    
    let session: URLSession
    private let ownsSession: Bool
    let uploadCoordinator: WebDAVUploadCoordinator
    let uploadSession: URLSession
    let downloadCoordinator: WebDAVDownloadCoordinator
    let downloadSession: URLSession
    private(set) var baseURL: URL?
    private(set) var credentials: URLCredential?
    
    public init(baseURL: URL? = nil, username: String? = nil, password: String? = nil, session: URLSession? = nil) {
        let config = URLSessionConfiguration.default
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 86400 // 24小时，支持任意大文件传输
        config.httpMaximumConnectionsPerHost = 16 // 提升并发上限避免请求排队
        self.session = session ?? URLSession(configuration: config, delegate: WebDAVTransferDelegate(), delegateQueue: nil)
        self.ownsSession = session == nil
        let coordinator = WebDAVUploadCoordinator()
        self.uploadCoordinator = coordinator
        self.uploadSession = URLSession(configuration: self.session.configuration, delegate: coordinator, delegateQueue: nil)
        let downloader = WebDAVDownloadCoordinator()
        self.downloadCoordinator = downloader
        self.downloadSession = URLSession(configuration: self.session.configuration, delegate: downloader, delegateQueue: nil)
        if let baseURL = baseURL, let username = username, let password = password {
            self.baseURL = baseURL
            self.credentials = URLCredential(user: username, password: password, persistence: .forSession)
        }
    }
    
    deinit {
        uploadSession.invalidateAndCancel()
        downloadSession.invalidateAndCancel()
        if ownsSession { session.invalidateAndCancel() }
    }

    // MARK: - Configuration
    
    /// 配置 WebDAV 服务器
    public func configure(baseURL: URL, username: String, password: String) {
        self.baseURL = baseURL
        self.credentials = URLCredential(user: username, password: password, persistence: .forSession)
    }
    
    /// Mutation paths cannot identify the collection itself. Both inputs
    /// remain logical paths; validate before issuing any network request.
    func mutationURL(for path: String) throws -> URL {
        guard !path.split(separator: "/").isEmpty else { throw WebDAVError.invalidPath }
        let url = try buildURL(for: path)
        guard let baseURL, url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) != baseURL.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) else { throw WebDAVError.invalidPath }
        return url
    }

    func mutationPair(from source: String, to destination: String) throws -> (URL, URL) {
        let a = try mutationURL(for: source), b = try mutationURL(for: destination)
        guard a.path != b.path, !b.path.hasPrefix(a.path + "/"), !a.path.hasPrefix(b.path + "/") else { throw WebDAVError.invalidPath }
        return (a, b)
    }
    public func buildURL(for path: String) throws -> URL {
        try WebDAVPathResolver.buildURL(for: path, baseURL: baseURL)
    }
}
