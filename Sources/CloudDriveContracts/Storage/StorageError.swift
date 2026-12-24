import Foundation

public enum StorageError: Error, LocalizedError, Sendable {
    case notConfigured
    case notFound
    case invalidOperation
    case fileSystemError(String)
    case permissionDenied
    case authenticationFailed
    case networkError(String)
    case serverError(statusCode: Int, message: String)
    case notSupported(String)
    case indeterminateMutation(String)
    
    public var errorDescription: String? {
        switch self {
        case .notConfigured:
            return "Storage not configured"
        case .notFound:
            return "File or directory not found"
        case .invalidOperation:
            return "Invalid operation"
        case .fileSystemError(let msg):
            return "File system error: \(msg)"
        case .permissionDenied:
            return "Permission denied"
        case .authenticationFailed:
            return "Authentication failed; check credentials"
        case .networkError(let msg):
            return "Network error: \(msg)"
        case .serverError(let code, let msg):
            return "Server error (status \(code)): \(msg)"
        case .notSupported(let msg):
            return "Unsupported storage operation: \(msg)"
        case .indeterminateMutation(let msg):
            return "Mutation outcome uncertain: \(msg)"
        }
    }
    
    public static func fileSystemError(_ error: Error) -> StorageError {
        return .fileSystemError(error.localizedDescription)
    }
}

public extension StorageError {
    var isPreconditionFailure: Bool {
        if case .serverError(let status, _) = self { return status == 412 }
        return false
    }

    var statusCode: Int? {
        switch self {
        case .serverError(let status, _):
            return status
        case .notFound:
            return 404
        case .permissionDenied:
            return 403
        case .authenticationFailed:
            return 401
        default:
            return nil
        }
    }
}

/// Safe failure metadata for activity logs. No response bodies, URLs, tokens
/// or arbitrary localized error text are needed for the structured row.
public struct StorageAuditFailure: Sendable {
    public let reason: String
    public let status: Int?
    public init(_ error: Error) {
        func classify(_ status: Int) -> String {
            switch status {
            case 401: return "authentication"
            case 403: return "permission"
            case 404: return "notFound"
            case 408, 504: return "timedOut"
            case 409, 412: return "revision"
            case 429: return "rateLimited"
            default: return "serverError"
            }
        }
        if let storage = error as? StorageError {
            switch storage {
            case .serverError(let code, _): reason = classify(code); status = code
            case .authenticationFailed: reason = "authentication"; status = nil
            case .permissionDenied: reason = "permission"; status = nil
            case .notFound: reason = "notFound"; status = nil
            case .networkError(let text): reason = text.lowercased().contains("timeout") || text.lowercased().contains("timed out") ? "timedOut" : "network"; status = nil
            case .fileSystemError: reason = "localIO"; status = nil
            case .notSupported: reason = "unsupported"; status = nil
            case .invalidOperation: reason = "invalidOperation"; status = nil
            case .notConfigured: reason = "notConfigured"; status = nil
            case .indeterminateMutation: reason = "resultUnconfirmed"; status = nil
            }
        } else if let dav = error as? WebDAVError {
            switch dav {
            case .serverError(let code): reason = classify(code); status = code
            case .timeout: reason = "timedOut"; status = nil
            case .notConnectedToInternet: reason = "network"; status = nil
            case .authenticationFailed: reason = "authentication"; status = nil
            case .fileNotFound: reason = "notFound"; status = nil
            case .invalidResponse, .parseError: reason = "invalidResponse"; status = nil
            default: reason = "invalidOperation"; status = nil
            }
        } else if error is CancellationError {
            reason = "cancelled"; status = nil
        } else if let url = error as? URLError {
            reason = url.code == .timedOut ? "timedOut" : url.code == .cancelled ? "cancelled" : "network"
            status = nil
        } else if (error as NSError).domain == NSCocoaErrorDomain {
            reason = "localIO"; status = nil
        } else {
            reason = "unknown"; status = nil
        }
    }
}
