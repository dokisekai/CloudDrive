import Foundation
import CryptoKit
import Security
import CloudDriveContracts

/// Native public-client OAuth. The provider registration identifies CloudDrive;
/// account credentials never pass through CloudDrive. No confidential secret is
/// embedded in the application. Google desktop client credentials are optional
/// registration inputs, not server credentials.
public enum CloudOAuthProvider: String, CaseIterable, Identifiable, Sendable {
    case oneDrive, dropbox, googleDrive
    public var id: String { rawValue }
    public var displayName: String {
        switch self { case .oneDrive: return "OneDrive"; case .dropbox: return "Dropbox"; case .googleDrive: return "Google Drive" }
    }
    public var authorizationEndpoint: URL {
        switch self {
        case .oneDrive: return URL(string: "https://login.microsoftonline.com/common/oauth2/v2.0/authorize")!
        case .dropbox: return URL(string: "https://www.dropbox.com/oauth2/authorize")!
        case .googleDrive: return URL(string: "https://accounts.google.com/o/oauth2/v2/auth")!
        }
    }
    public var tokenEndpoint: URL {
        switch self {
        case .oneDrive: return URL(string: "https://login.microsoftonline.com/common/oauth2/v2.0/token")!
        case .dropbox: return URL(string: "https://api.dropboxapi.com/oauth2/token")!
        case .googleDrive: return URL(string: "https://oauth2.googleapis.com/token")!
        }
    }
    public var scopes: String {
        switch self {
        case .oneDrive: return "https://graph.microsoft.com/Files.ReadWrite offline_access"
        case .dropbox: return "files.metadata.read files.metadata.write files.content.read files.content.write account_info.read"
        case .googleDrive: return "https://www.googleapis.com/auth/drive.file"
        }
    }
    public var callbackPort: UInt16 {
        switch self { case .oneDrive: return 53681; case .dropbox: return 53682; case .googleDrive: return 53683 }
    }
    public var redirectURI: URL { URL(string: "http://127.0.0.1:\(callbackPort)/oauth2/callback")! }
}

public struct CloudOAuthAuthorization: Sendable {
    public let provider: CloudOAuthProvider
    public let clientID: String
    public let state: String
    private let verifier: String
    public init(provider: CloudOAuthProvider, clientID: String) throws {
        let clean = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { throw StorageError.notConfigured }
        self.provider = provider
        self.clientID = clean
        state = try Self.randomToken()
        verifier = try Self.randomToken()
    }
    private static func randomToken() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw StorageError.invalidOperation
        }
        return Data(bytes).base64URL
    }
    public var authorizationURL: URL {
        let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64URL
        var parts = URLComponents(url: provider.authorizationEndpoint, resolvingAgainstBaseURL: false)!
        var parameters = [
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "redirect_uri", value: provider.redirectURI.absoluteString),
            URLQueryItem(name: "scope", value: provider.scopes),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256")
        ]
        switch provider {
        case .oneDrive: parameters.append(URLQueryItem(name: "prompt", value: "select_account"))
        case .dropbox: parameters.append(URLQueryItem(name: "token_access_type", value: "offline"))
        case .googleDrive:
            parameters.append(URLQueryItem(name: "access_type", value: "offline"))
            parameters.append(URLQueryItem(name: "prompt", value: "consent select_account"))
        }
        parts.queryItems = parameters
        return parts.url!
    }
    /// Reject missing/duplicate state, mismatched endpoint, error and injected code.
    /// A matching OAuth error is a completed (denied) attempt, rather than
    /// a forged callback or a reason to wait for the timeout.
    public func matchesCallback(_ callback: URL) -> Bool {
        guard let uri = URLComponents(url: callback, resolvingAgainstBaseURL: false),
              uri.scheme == provider.redirectURI.scheme, uri.host == provider.redirectURI.host,
              uri.port == provider.redirectURI.port, uri.path == provider.redirectURI.path,
              uri.user == nil, uri.password == nil, uri.fragment == nil else { return false }
        let states = (uri.queryItems ?? []).filter { $0.name == "state" }
        return states.count == 1 && states.first?.value == state
    }
    public func authorizationCode(from callback: URL) throws -> String {
        guard matchesCallback(callback), let uri = URLComponents(url: callback, resolvingAgainstBaseURL: false) else {
            throw StorageError.authenticationFailed
        }
        let items = uri.queryItems ?? []
        func single(_ name: String) -> String? {
            let hits = items.filter { $0.name == name }
            return hits.count == 1 ? hits[0].value : nil
        }
        guard !items.contains(where: { $0.name == "error" }),
              let code = single("code"), !code.isEmpty else { throw StorageError.authenticationFailed }
        return code
    }
    public func exchange(callback: URL, desktopClientSecret: String? = nil, session: URLSession = .shared) async throws -> CloudOAuthTokens {
        let code = try authorizationCode(from: callback)
        return try await CloudOAuthTransport.exchange(provider: provider, clientID: clientID, desktopClientSecret: desktopClientSecret, fields: [
            "grant_type": "authorization_code", "code": code,
            "redirect_uri": provider.redirectURI.absoluteString, "code_verifier": verifier
        ], session: session)
    }
}

/// Secrets are intentionally not Codable; a credential store must explicitly
/// persist a refresh token after account identity and release qualification.
public struct CloudOAuthTokens: Sendable {
    public let accessToken: String
    public let refreshToken: String?
    public let expiresAt: Date
    public init(accessToken: String, refreshToken: String?, expiresAt: Date) {
        self.accessToken = accessToken; self.refreshToken = refreshToken; self.expiresAt = expiresAt
    }
}

public actor CloudOAuthTokenSession {
    private let provider: CloudOAuthProvider
    private let clientID: String
    private let desktopClientSecret: String?
    private let session: URLSession
    private var tokens: CloudOAuthTokens
    private var refreshTask: Task<CloudOAuthTokens, Error>?
    public init(provider: CloudOAuthProvider, clientID: String, desktopClientSecret: String? = nil,
                tokens: CloudOAuthTokens, session: URLSession = .shared) {
        self.provider = provider; self.clientID = clientID; self.desktopClientSecret = desktopClientSecret
        self.tokens = tokens; self.session = session
    }
    public func accessToken() async throws -> String {
        if tokens.expiresAt.timeIntervalSinceNow > 60 { return tokens.accessToken }
        if let refreshTask { return try await refreshTask.value.accessToken }
        guard let refresh = tokens.refreshToken, !refresh.isEmpty else { throw StorageError.authenticationFailed }
        let provider = provider, clientID = clientID, desktopClientSecret = desktopClientSecret, session = session
        let task = Task {
            try await CloudOAuthTransport.exchange(provider: provider, clientID: clientID, desktopClientSecret: desktopClientSecret,
                fields: ["grant_type":"refresh_token", "refresh_token":refresh], session: session)
        }
        refreshTask = task
        defer { refreshTask = nil }
        let next = try await task.value
        tokens = CloudOAuthTokens(accessToken: next.accessToken, refreshToken: next.refreshToken ?? refresh, expiresAt: next.expiresAt)
        return tokens.accessToken
    }
}

/// A redacted token-endpoint rejection; never retain arbitrary response body,
/// credentials, authorization URLs, or the provider error description.
public struct CloudOAuthTokenRejection: Error, Sendable {
    public let statusCode: Int
    public let category: String
    public let clientCredentialRequired: Bool
}

private enum CloudOAuthTransport {
    private struct ErrorResponse: Decodable {
        let error: String?
        let error_description: String?
    }
    private struct TokenResponse: Decodable {
        let access_token: String
        let refresh_token: String?
        let expires_in: Double
        let token_type: String
    }
    static func exchange(provider: CloudOAuthProvider, clientID: String, desktopClientSecret: String?,
                         fields: [String:String], session: URLSession) async throws -> CloudOAuthTokens {
        var parameters = fields
        parameters["client_id"] = clientID
        if provider == .googleDrive, let desktopClientSecret, !desktopClientSecret.isEmpty {
            parameters["client_secret"] = desktopClientSecret
        }
        // RFC 3986 unreserved escaping; '+' is not allowed to become a space.
        func encode(_ value: String) -> String {
            value.addingPercentEncoding(withAllowedCharacters: CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~"))!
        }
        let body = parameters.sorted { $0.key < $1.key }.map { "\(encode($0.key))=\(encode($0.value))" }.joined(separator: "&")
        var request = URLRequest(url: provider.tokenEndpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.httpMethod = "POST"
        request.httpBody = Data(body.utf8)
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        // Disallow redirects so neither authorization code nor refresh token
        // can be sent to any other endpoint, including on HTTP 307/308.
        let (data, response) = try await session.data(for: request, delegate: NoRedirect())
        guard let http = response as? HTTPURLResponse, http.url == provider.tokenEndpoint else { throw StorageError.authenticationFailed }
        guard (200..<300).contains(http.statusCode) else {
            let parsed = try? JSONDecoder().decode(ErrorResponse.self, from: data)
            let safeCategories = ["invalid_request", "invalid_client", "invalid_grant", "unauthorized_client",
                                  "invalid_scope", "access_denied", "temporarily_unavailable", "server_error"]
            let category = parsed?.error.flatMap { safeCategories.contains($0) ? $0 : nil } ?? "other"
            let detail = parsed?.error_description?.lowercased() ?? ""
            let requiresCredential = provider == .googleDrive && detail.contains("client_secret") &&
                (detail.contains("missing") || detail.contains("required") || detail.contains("invalid"))
            throw CloudOAuthTokenRejection(statusCode: http.statusCode, category: category,
                                           clientCredentialRequired: requiresCredential)
        }
        guard let decoded = try? JSONDecoder().decode(TokenResponse.self, from: data),
              !decoded.access_token.isEmpty, decoded.token_type.lowercased() == "bearer",
              decoded.expires_in.isFinite, decoded.expires_in > 0 else { throw StorageError.authenticationFailed }
        return CloudOAuthTokens(accessToken: decoded.access_token, refreshToken: decoded.refresh_token,
                               expiresAt: Date().addingTimeInterval(decoded.expires_in))
    }
    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
}

private extension Data {
    var base64URL: String { base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "") }
}
