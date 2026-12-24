import Foundation
import CloudDriveContracts
import CloudDriveSupport
import CryptoKit
import SwiftyDropbox

/// Dropbox HTTP API v2. The driver accepts a caller-owned OAuth token supplier;
/// refreshing credentials is deliberately outside the storage transport.
public final class DropboxStorageClient: StorageClient {
    private let accessToken: @Sendable () async throws -> String
    private let rootPath: String
    private let sdkLoopbackPort: UInt16?
    private let cooperatingNamespace: Bool
    private let downloader: WebDAVDownloadCoordinator
    private let downloadSession: URLSession
    private static let chunkSize = 8 * 1024 * 1024
    private static let maxFileSize: Int64 = 350_000_000_000

    public convenience init(accessToken: @escaping @Sendable () async throws -> String,
                            rootPath: String = "/", session: URLSession = .shared, cooperatingNamespace: Bool = false) {
        self.init(accessToken: accessToken, rootPath: rootPath, session: session, sdkLoopbackPort: nil, cooperatingNamespace: cooperatingNamespace)
    }
    /// A loopback-only regression client, whose credential is always synthetic.
    /// No configured user token can reach the unencrypted fixture transport.
    public static func isolatedRegressionClient(port: UInt16, rootPath: String = "/", session: URLSession, cooperatingNamespace: Bool = false) -> DropboxStorageClient {
        DropboxStorageClient(accessToken: { "fixture-only-token" }, rootPath: rootPath, session: session, sdkLoopbackPort: port, cooperatingNamespace: cooperatingNamespace)
    }
    private init(accessToken: @escaping @Sendable () async throws -> String,
                 rootPath: String, session: URLSession, sdkLoopbackPort: UInt16?, cooperatingNamespace: Bool) {
        self.accessToken = accessToken
        self.rootPath = rootPath
        self.sdkLoopbackPort = sdkLoopbackPort
        self.cooperatingNamespace = cooperatingNamespace
        let downloader = WebDAVDownloadCoordinator(allowsRedirects: false)
        self.downloader = downloader
        let configuration = session.configuration
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpCookieStorage = nil
        self.downloadSession = URLSession(configuration: configuration, delegate: downloader, delegateQueue: nil)
    }

    // Only the isolated live driver suite calls this after creating a fresh
    // random scratch directory. Never opt an account root into cooperation.
    func qualificationScopedClient(rootName: String) async throws -> DropboxStorageClient {
        let prefix = "CD-OAuth-QA-"
        guard try Self.canonicalPath(rootPath) == "/", rootName.hasPrefix(prefix),
              let id = UUID(uuidString: String(rootName.dropFirst(prefix.count))),
              rootName == prefix + id.uuidString.lowercased(),
              let root = try await currentResource(path: "/" + rootName), root.isDirectory else {
            throw StorageError.invalidOperation
        }
        return .init(accessToken: accessToken, rootPath: "/" + rootName, cooperatingNamespace: true)
    }

    deinit { downloadSession.invalidateAndCancel() }

    // Dropbox's path namespace is case-insensitive, revisions are opaque and
    // folder operations do not offer compare-and-swap emptiness. Only opt-in
    // cooperating single-writer namespaces may exercise the managed primitives.
    // Production admission stays OFF until the real isolated vault qualifies.
    public var requiresETagForUpdate: Bool { true }
    public var requiresVersionedFileDelete: Bool { true }
    public var requiresVerifiedDirectoryDeleteAdmission: Bool { true }
    public var supportsManagedFileMovePhases: Bool { cooperatingNamespace }
    public var supportsSourceScopedDirectoryMovePlan: Bool { cooperatingNamespace }
    public var supportsProductionVaultTrash: Bool { false }
    public var capabilities: StorageCapabilities {
        StorageCapabilities(supportsResumableDownload: true, supportsServerSideMove: false,
                            supportsServerSideCopy: false, maxUploadFileSize: Self.maxFileSize)
    }

    private struct Metadata: Decodable {
        let tag: String?
        let name: String
        let pathLower: String?
        let pathDisplay: String?
        let rev: String?
        let size: Int64?
        let serverModified: String?
        let contentHash: String?
        enum CodingKeys: String, CodingKey {
            case tag = ".tag", name, rev, size
            case pathLower = "path_lower"
            case pathDisplay = "path_display"
            case serverModified = "server_modified"
            case contentHash = "content_hash"
        }
        init(_ metadata: Files.Metadata) {
            let file = metadata as? Files.FileMetadata
            tag = file != nil ? "file" : (metadata is Files.FolderMetadata ? "folder" : "unknown")
            name = metadata.name
            pathLower = metadata.pathLower
            pathDisplay = metadata.pathDisplay
            rev = file?.rev
            size = file.flatMap { Int64(exactly: $0.size) }
            serverModified = file.map { ISO8601DateFormatter().string(from: $0.serverModified) }
            contentHash = file?.contentHash
        }
        var isDirectory: Bool { tag == "folder" }
        var etag: String? { rev.flatMap(DropboxStorageClient.revisionTag) }
    }

    private static func revisionTag(_ raw: String) -> String? {
        // Dropbox specifies an opaque revision string of at least 9 bytes;
        // accept only printable ASCII and no delimiter characters.
        guard raw.utf8.count >= 9, raw.utf8.count <= 256,
              raw.utf8.allSatisfy({ ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) }) else { return nil }
        return "\"" + raw + "\""
    }
    private static func rawRevision(_ etag: String) throws -> String {
        guard let tag = try StorageContentVerification.mutationETag(etag, required: true) else {
            throw StorageError.invalidOperation
        }
        let raw = String(tag.dropFirst().dropLast())
        guard revisionTag(raw) == tag else { throw preconditionFailure() }
        return raw
    }
    private static func preconditionFailure() -> StorageError {
        .serverError(statusCode: 412, message: "Dropbox revision or target conflict")
    }
    private static func invalidResponse() -> StorageError {
        .serverError(statusCode: 502, message: "Invalid Dropbox response")
    }

    private static func canonicalPath(_ path: String) throws -> String {
        let parts = path.split(separator: "/", omittingEmptySubsequences: true)
        guard parts.allSatisfy({ $0 != "." && $0 != ".." && !$0.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7f }) }) else {
            throw StorageError.invalidOperation
        }
        return parts.isEmpty ? "/" : "/" + parts.joined(separator: "/")
    }
    private func physicalPath(_ logical: String) throws -> String {
        let root = try Self.canonicalPath(rootPath)
        let path = try Self.canonicalPath(logical)
        if root == "/" { return path == "/" ? "" : path }
        return path == "/" ? root : root + path
    }
    private func nonRootPath(_ logical: String) throws -> String {
        guard try Self.canonicalPath(logical) != "/" else { throw StorageError.invalidOperation }
        return try physicalPath(logical)
    }

    private static func encode(_ args: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: args, options: [.sortedKeys, .withoutEscapingSlashes])
    }
    /// Dropbox-API-Arg is JSON in an HTTP header, so escape non-ASCII UTF-16
    /// scalars (including surrogate pairs) rather than percent-encoding them.
    private static func header(_ args: [String: Any]) throws -> String {
        guard let json = String(data: try encode(args), encoding: .utf8) else { throw StorageError.invalidOperation }
        return json.utf16.map { unit in
            unit < 128 ? String(UnicodeScalar(unit)!) : String(format: "\\u%04x", unit)
        }.joined()
    }
    private func request(_ route: String, content: Bool, args: [String: Any]) async throws -> URLRequest {
        let token = try await accessToken()
        guard !token.isEmpty, token.utf8.allSatisfy({ $0 > 0x20 && $0 < 0x7f }) else {
            throw StorageError.authenticationFailed
        }
        let host = content ? "content.dropboxapi.com" : "api.dropboxapi.com"
        guard let url = URL(string: "https://\(host)/2/files/\(route)") else { throw StorageError.invalidOperation }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = "POST"
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if content {
            request.setValue(try Self.header(args), forHTTPHeaderField: "Dropbox-API-Arg")
        } else {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try Self.encode(args)
        }
        return request
    }
    private static func errorTags(_ data: Data) -> [String] {
        guard data.count <= 1024 * 1024,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              var value = object["error"] as? [String: Any] else { return [] }
        var tags: [String] = []
        for _ in 0..<8 {
            guard let tag = value[".tag"] as? String else { break }
            tags.append(tag)
            guard let nested = value[tag] as? [String: Any] else { break }
            value = nested
        }
        return tags
    }
    private static func validate(_ response: URLResponse, body: Data) throws -> HTTPURLResponse {
        guard let http = response as? HTTPURLResponse else { throw invalidResponse() }
        if let throttle = StorageRetryAdvice.throttledResponse(http) { throw throttle }
        switch http.statusCode {
        case 200...299: return http
        case 401: throw StorageError.authenticationFailed
        case 403: throw StorageError.permissionDenied
        case 404: throw StorageError.notFound
        case 409:
            let tags = errorTags(body)
            if tags.contains("not_found") { throw StorageError.notFound }
            if tags.contains("conflict") || tags.contains("invalid_revision") || tags.contains("parent_rev_mismatch") {
                throw preconditionFailure()
            }
            if tags.contains("too_many_write_operations") {
                throw StorageError.serverError(statusCode: 429, message: "Dropbox write throttled")
            }
            throw StorageError.serverError(statusCode: 409, message: "Dropbox operation rejected")
        default: throw StorageError.serverError(statusCode: http.statusCode, message: "Dropbox operation rejected")
        }
    }
    private static func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        guard data.count <= 16 * 1024 * 1024, let value = try? JSONDecoder().decode(type, from: data) else { throw invalidResponse() }
        return value
    }

    private func sdkClient() async throws -> DropboxClient {
        let token = try await accessToken()
        guard !token.isEmpty, token.utf8.allSatisfy({ $0 > 0x20 && $0 < 0x7f }) else {
            throw StorageError.authenticationFailed
        }
        var configuration = NetworkSessionConfiguration(kind: .ephemeral)
        configuration.timeoutIntervalForRequest = 100
        configuration.urlCache = nil
        let hosts: BaseHosts
        if let port = sdkLoopbackPort {
            guard token == "fixture-only-token", port > 0 else { throw StorageError.invalidOperation }
            let loopback = "http://127.0.0.1:\(port)"
            hosts = BaseHosts(apiHost: loopback, contentHost: loopback, notifyHost: loopback)
        } else {
            hosts = BaseHosts(apiHost: "https://api.dropboxapi.com", contentHost: "https://content.dropboxapi.com",
                              notifyHost: "https://notify.dropboxapi.com")
        }
        let transport = DropboxTransportClientImpl(accessToken: token, baseHosts: hosts, sessionConfiguration: configuration)
        // The OAuth supplier is called before every SDK request (including every
        // chunk). No SDK keychain/global client or persistent background session.
        return DropboxClient(transportClient: transport)
    }
    /// The SDK's cancel() clears its completion handler immediately. A bare
    /// async response() can therefore never resume when a Finder task is
    /// canceled mid-flight. Own the continuation and resolve it exactly once.
    private static func waitSDK<T, E>(
        register: @escaping (@escaping (T?, CallError<E>?) -> Void) -> Void,
        cancel: @escaping () -> Void
    ) async throws -> T {
        let waiter = DropboxSDKWaiter<T>()
        return try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                guard waiter.install(continuation) else { return }
                register { result, error in
                    if let result { waiter.complete(.success(result)) }
                    else if let error { waiter.complete(.failure(error)) }
                    else { waiter.complete(.failure(Self.invalidResponse())) }
                }
            }
        }, onCancel: {
            // Complete first, then ask the SDK to cancel its network task.
            waiter.complete(.failure(CancellationError()))
            cancel()
        })
    }
    private func sdkRPC<R: JSONSerializer, E: JSONSerializer>(
        _ make: (DropboxClient) -> RpcRequest<R, E>
    ) async throws -> R.ValueType {
        try Task.checkCancellation()
        let sdk = try await sdkClient()
        defer { sdk.shutdown() }
        let request = make(sdk)
        do {
            return try await Self.waitSDK(register: { request.response(completionHandler: $0) },
                                          cancel: { request.cancel() })
        } catch let error as CallError<E.ValueType> {
            if Task.isCancelled { throw CancellationError() }
            throw Self.mapSDKError(error)
        }
    }
    private func sdkUpload<R: JSONSerializer, E: JSONSerializer>(
        progress: @escaping (Double) -> Void,
        _ make: (DropboxClient) -> UploadRequest<R, E>
    ) async throws -> R.ValueType {
        try Task.checkCancellation()
        let sdk = try await sdkClient()
        defer { sdk.shutdown() }
        let request = make(sdk).progress { progress(min(0.99, max(0, $0.fractionCompleted))) }
        do {
            return try await Self.waitSDK(register: { request.response(completionHandler: $0) },
                                          cancel: { request.cancel() })
        } catch let error as CallError<E.ValueType> {
            if Task.isCancelled { throw CancellationError() }
            let mapped = Self.mapSDKError(error)
            if StorageContentVerification.isDefinitiveUploadRejection(mapped) { throw mapped }
            throw StorageUploadAttemptError(underlying: mapped)
        }
    }

    private static func mapSDKError<E>(_ error: CallError<E>) -> Error {
        // SDK error descriptions may include paths, request identifiers, or API
        // payloads. Map typed errors only; never expose the underlying response.
        switch error {
        case .authError: return StorageError.authenticationFailed
        case .accessError: return StorageError.permissionDenied
        case .rateLimitError(let limit, _, _, _):
            return StorageError.serverError(statusCode: 429, message: "retry-after:" + String(min(86400, limit.retryAfter)))
        case .badInputError: return StorageError.serverError(statusCode: 400, message: "Dropbox request rejected")
        case .internalServerError(let status, _, _):
            return StorageError.serverError(statusCode: status, message: "Dropbox server error")
        case .httpError(let status, _, _):
            if status == 404 { return StorageError.notFound }
            return StorageError.serverError(statusCode: status ?? 502, message: "Dropbox HTTP error")
        case .routeError(let box, _, _, _):
            return mapSDKRouteError(box.unboxed)
        case .clientError(.urlSessionError(let error)):
            let nsError = error as NSError
            if nsError.domain == NSURLErrorDomain { return URLError(URLError.Code(rawValue: nsError.code)) }
            return StorageError.networkError("Dropbox transport failed")
        case .clientError(.oauthError): return StorageError.authenticationFailed
        case .clientError(.fileAccessError): return StorageError.fileSystemError("Dropbox SDK file access failed")
        case .serializationError, .reconnectionError, .clientError:
            return invalidResponse()
        }
    }
    private static func mapSDKRouteError(_ value: Any) -> StorageError {
        func lookup(_ error: Files.LookupError) -> StorageError {
            switch error {
            case .notFound: return .notFound
            case .malformedPath: return .invalidOperation
            case .restrictedContent, .locked: return .permissionDenied
            default: return .serverError(statusCode: 409, message: "Dropbox lookup rejected")
            }
        }
        func write(_ error: Files.WriteError) -> StorageError {
            switch error {
            case .conflict: return preconditionFailure()
            case .tooManyWriteOperations: return .serverError(statusCode: 429, message: "Dropbox write throttled")
            case .noWritePermission, .teamFolder, .operationSuppressed: return .permissionDenied
            case .malformedPath, .disallowedName: return .invalidOperation
            default: return .serverError(statusCode: 409, message: "Dropbox write rejected")
            }
        }
        switch value {
        case let error as Files.GetMetadataError:
            if case .path(let reason) = error { return lookup(reason) }
        case let error as Files.ListFolderError:
            if case .path(let reason) = error { return lookup(reason) }
        case let error as Files.DownloadError:
            if case .path(let reason) = error { return lookup(reason) }
        case let error as Files.CreateFolderError:
            if case .path(let reason) = error { return write(reason) }
        case let error as Files.DeleteError:
            switch error {
            case .pathLookup(let reason): return lookup(reason)
            case .pathWrite(let reason): return write(reason)
            case .tooManyWriteOperations: return .serverError(statusCode: 429, message: "Dropbox write throttled")
            default: break
            }
        case let error as Files.RelocationError:
            switch error {
            case .fromLookup(let reason): return lookup(reason)
            case .fromWrite(let reason), .to(let reason): return write(reason)
            case .internalError: return .indeterminateMutation("Dropbox relocation result uncertain")
            default: break
            }
        case let error as Files.UploadError:
            if case .path(let reason) = error { return write(reason.reason) }
            if case .propertiesError = error { return .indeterminateMutation("Dropbox upload property result uncertain") }
        case let error as Files.UploadSessionFinishError:
            if case .path(let reason) = error { return write(reason) }
            if case .tooManyWriteOperations = error { return .serverError(statusCode: 429, message: "Dropbox write throttled") }
            if case .propertiesError = error { return .indeterminateMutation("Dropbox upload property result uncertain") }
        default: break
        }
        return .serverError(statusCode: 409, message: "Dropbox operation rejected")
    }

    private func resource(_ metadata: Metadata, logical: String, knownFolderResponse: Bool = false) throws -> StorageResource {
        let path = try Self.canonicalPath(logical)
        let actual = try physicalPath(path)
        let exactName = (actual as NSString).lastPathComponent
        let isDirectory = metadata.isDirectory || (knownFolderResponse && metadata.tag == nil && metadata.rev == nil && metadata.size == nil)
        if let display = metadata.pathDisplay, display.lowercased() == actual.lowercased(),
           !display.utf8.elementsEqual(actual.utf8) {
            throw StorageError.serverError(statusCode: 412, message: "Dropbox case-folded path alias conflicts with exact encrypted name")
        }
        guard metadata.tag == "file" || isDirectory || (metadata.tag == nil && metadata.rev != nil),
              metadata.name.utf8.elementsEqual(exactName.utf8),
              let reportedPath = metadata.pathLower, reportedPath.lowercased() == actual.lowercased(),
              let displayPath = metadata.pathDisplay, displayPath.utf8.elementsEqual(actual.utf8),
              isDirectory || (metadata.etag != nil && metadata.size.map { $0 >= 0 } == true) else {
            // Never accept another same-casefolded path as the requested
            // encrypted filename. Dropbox is not a case-sensitive namespace.
            throw Self.invalidResponse()
        }
        return StorageResource(path: path, displayName: metadata.name, isDirectory: isDirectory,
                               contentLength: metadata.size ?? 0,
                               lastModified: metadata.serverModified.flatMap { ISO8601DateFormatter().date(from: $0) },
                               etag: metadata.etag)
    }

    public func listDirectory(path: String) async throws -> [StorageResource] {
        let logical = try Self.canonicalPath(path)
        if !(try physicalPath(logical)).isEmpty {
            guard let metadata = try await currentResource(path: logical), metadata.isDirectory else { throw StorageError.notFound }
        }
        let physical = try physicalPath(logical)
        var page = try await sdkRPC { $0.files.listFolder(path: physical, recursive: false, includeDeleted: false, limit: 500) }
        var output: [StorageResource] = []
        var names = Set<String>()
        var cursors = Set<String>()
        while true {
            for entry in page.entries {
                let name = entry.name
                guard !name.isEmpty, name != ".", name != "..", !name.contains("/"),
                      names.insert(name.lowercased()).inserted else { throw Self.invalidResponse() }
                let child = logical == "/" ? "/" + name : logical + "/" + name
                output.append(try resource(Metadata(entry), logical: child))
            }
            guard page.hasMore else { return output }
            guard !page.cursor.isEmpty, cursors.insert(page.cursor).inserted else { throw Self.invalidResponse() }
            try Task.checkCancellation()
            let cursor = page.cursor
            page = try await sdkRPC { $0.files.listFolderContinue(cursor: cursor) }
        }
    }

    public func currentResource(path: String) async throws -> StorageResource? {
        let logical = try Self.canonicalPath(path)
        let physical = try physicalPath(logical)
        // Dropbox's root has no get_metadata entry.
        if physical.isEmpty { return StorageResource(path: "/", displayName: "/", isDirectory: true, contentLength: 0) }
        guard let metadata = try await exactSDKMetadata(path: logical) else { return nil }
        return try resource(Metadata(metadata), logical: logical)
    }
    private func exactSDKMetadata(path: String) async throws -> Files.Metadata? {
        let physical = try physicalPath(path)
        guard !physical.isEmpty else { throw StorageError.invalidOperation }
        do {
            let metadata = try await sdkRPC { $0.files.getMetadata(path: physical, includeDeleted: false) }
            _ = try resource(Metadata(metadata), logical: path)
            return metadata
        } catch StorageError.notFound { return nil }
    }
    public func exists(path: String) async throws -> Bool { try await currentResource(path: path) != nil }
    public func remoteFileProbe(path: String) async throws -> (size: Int64, etag: String?)? {
        guard let item = try await currentResource(path: path), !item.isDirectory else { return nil }
        return (item.contentLength, item.etag)
    }

    public func createDirectory(path: String) async throws {
        let logical = try Self.canonicalPath(path)
        if logical == "/" {
            guard let root = try await currentResource(path: "/"), root.isDirectory else { throw StorageError.notFound }
            return
        }
        // Existing exact folders are idempotent; absent parents are created
        // recursively. An existing file or a case-colliding folder is rejected.
        let parent = (logical as NSString).deletingLastPathComponent
        if parent != "/", let parentItem = try await currentResource(path: parent) {
            guard parentItem.isDirectory else { throw Self.preconditionFailure() }
        } else if parent != "/" {
            try await createDirectory(path: parent)
        } else {
            guard let root = try await currentResource(path: "/"), root.isDirectory else { throw StorageError.notFound }
        }
        do {
            let physical = try nonRootPath(logical)
            let result = try await sdkRPC { $0.files.createFolderV2(path: physical, autorename: false) }
            guard try resource(Metadata(result.metadata), logical: logical).isDirectory else { throw Self.invalidResponse() }
        } catch let error as StorageError where error.isPreconditionFailure {
            guard let item = try await currentResource(path: logical), item.isDirectory else { throw error }
        }
    }
    public func delete(path: String) async throws { try await delete(path: path, expectedETag: nil) }
    public func delete(path: String, expectedETag: String?) async throws {
        let physical = try nonRootPath(path)
        guard let remote = try await exactSDKMetadata(path: path) else { throw StorageError.notFound }
        let current = try resource(Metadata(remote), logical: path)
        if current.isDirectory {
            guard expectedETag == nil, let folder = remote as? Files.FolderMetadata else { throw Self.preconditionFailure() }
            // delete_v2 would recursively remove all descendants. Never dispatch
            // it to a nonempty collection. Folder ID prevents deleting a path-
            // replacement, but emptiness is protected by the single-writer rule.
            try await deleteEmptyExactFolder(path: path, folderID: folder.id)
            return
        }
        var parentRev: String?
        if let expectedETag {
            guard ContentRevision.sameStrongETag(current.etag, expectedETag) else { throw Self.preconditionFailure() }
            parentRev = try Self.rawRevision(expectedETag)
        } else if cooperatingNamespace {
            // Qualified callers must provide the accepted file revision. The
            // driver must not silently change it to whatever happens to be current.
            throw Self.preconditionFailure()
        }
        let result = try await sdkRPC { $0.files.deleteV2(path: physical, parentRev: parentRev) }
        let deleted = try resource(Metadata(result.metadata), logical: path)
        if let expectedETag, !ContentRevision.sameStrongETag(deleted.etag, expectedETag) {
            throw StorageError.indeterminateMutation("Dropbox delete revision differs")
        }
    }

    public func move(from sourcePath: String, to destinationPath: String) async throws {
        _ = try await moveWithRevision(from: sourcePath, to: destinationPath, expectedETag: nil)
    }
    public func moveWithRevision(from sourcePath: String, to destinationPath: String, expectedETag: String?) async throws -> String? {
        if let expectedETag {
            guard cooperatingNamespace else { throw StorageError.notSupported("Dropbox managed move requires a cooperating namespace") }
            return try await movePinnedFile(from: sourcePath, to: destinationPath, revision: expectedETag, maximum: nil)
        }
        guard !cooperatingNamespace else { throw Self.preconditionFailure() }
        return try await relocate("move_v2", source: sourcePath, destination: destinationPath)
    }
    public func move(from sourcePath: String, to destinationPath: String, expectedETag: String?) async throws {
        _ = try await moveWithRevision(from: sourcePath, to: destinationPath, expectedETag: expectedETag)
    }
    public func copy(from sourcePath: String, to destinationPath: String) async throws {
        _ = try await relocate("copy_v2", source: sourcePath, destination: destinationPath)
    }
    public func copy(from sourcePath: String, to destinationPath: String, expectedETag: String?) async throws -> String? {
        guard expectedETag == nil else { throw StorageError.notSupported("Dropbox cannot condition a native copy on destination revision") }
        return try await relocate("copy_v2", source: sourcePath, destination: destinationPath)
    }
    private func relocate(_ route: String, source: String, destination: String) async throws -> String? {
        let from = try nonRootPath(source), to = try nonRootPath(destination)
        guard from.lowercased() != to.lowercased() else { throw StorageError.notSupported("Dropbox case-only relocation requires separate qualification") }
        guard try await currentResource(path: source) != nil else { throw StorageError.notFound }
        let parent = (try Self.canonicalPath(destination) as NSString).deletingLastPathComponent
        guard let targetParent = try await currentResource(path: parent), targetParent.isDirectory else { throw StorageError.notFound }
        // Target collisions are atomically rejected by autorename=false;
        // metadata observed before request is not a source-version guarantee.
        let result: Files.RelocationResult
        if route == "move_v2" {
            result = try await sdkRPC { $0.files.moveV2(fromPath: from, toPath: to, allowSharedFolder: false,
                                                       autorename: false, allowOwnershipTransfer: false) }
        } else {
            result = try await sdkRPC { $0.files.copyV2(fromPath: from, toPath: to, allowSharedFolder: false,
                                                       autorename: false, allowOwnershipTransfer: false) }
        }
        return try resource(Metadata(result.metadata), logical: destination).etag
    }
}

private final class DropboxSDKWaiter<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Error>?
    private var outcome: Result<Value, Error>?

    /// False means cancellation already won before registration.
    func install(_ value: CheckedContinuation<Value, Error>) -> Bool {
        let prior = lock.withLock { () -> Result<Value, Error>? in
            if let outcome { return outcome }
            continuation = value
            return nil
        }
        if let prior {
            value.resume(with: prior)
            return false
        }
        return true
    }
    func complete(_ value: Result<Value, Error>) {
        let continuation = lock.withLock { () -> CheckedContinuation<Value, Error>? in
            guard outcome == nil else { return nil }
            outcome = value
            let saved = self.continuation
            self.continuation = nil
            return saved
        }
        continuation?.resume(with: value)
    }
}

extension DropboxStorageClient {
    public func uploadFile(localURL: URL, to remotePath: String, progress: @escaping (Double) -> Void) async throws {
        _ = try await uploadFile(localURL: localURL, to: remotePath, mode: .forceOverwrite, progress: progress)
    }

    @discardableResult
    public func uploadFile(localURL: URL, to remotePath: String, mode: StorageWriteMode,
                           progress: @escaping (Double) -> Void) async throws -> String? {
        try await AsyncConcurrencyLimiter.storageUploads.withPermit {
            try await self.uploadUnbounded(localURL: localURL, to: remotePath, mode: mode, progress: progress)
        }
    }

    private func uploadUnbounded(localURL: URL, to remotePath: String, mode: StorageWriteMode,
                           progress: @escaping (Double) -> Void) async throws -> String? {
        let physical = try nonRootPath(remotePath)
        let logical = try Self.canonicalPath(remotePath)
        let parent = (logical as NSString).deletingLastPathComponent
        guard let parentResource = try await currentResource(path: parent), parentResource.isDirectory else { throw StorageError.notFound }
        let writeMode: Files.WriteMode
        switch mode {
        case .createIfAbsent: writeMode = .add
        case .replace(let expectedETag):
            writeMode = .update(try Self.rawRevision(expectedETag))
        case .forceOverwrite:
            // Explicit user-approved overwrite, but never an observed path alias.
            if let existing = try await currentResource(path: logical), existing.isDirectory { throw Self.preconditionFailure() }
            writeMode = .overwrite
        }
        let attributes = try FileManager.default.attributesOfItem(atPath: localURL.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular else { throw StorageError.invalidOperation }
        let handle = try FileHandle(forReadingFrom: localURL)
        defer { try? handle.close() }
        let length = try handle.seekToEnd()
        guard length <= UInt64(Self.maxFileSize) else { throw StorageError.invalidOperation }
        let size = Int64(length)
        try handle.seek(toOffset: 0)
        func chunk(_ count: Int) throws -> Data {
            try Task.checkCancellation()
            // FileHandle may return a short read before EOF; gather only one
            // bounded slice and never commit a partial buffer as the expected file.
            var data = Data()
            while data.count < count {
                let next = try handle.read(upToCount: count - data.count) ?? Data()
                guard !next.isEmpty else { throw StorageError.fileSystemError("Dropbox upload source changed") }
                data.append(next)
            }
            return data
        }
        func progressFor(_ sent: Int64, _ count: Int) -> (Double) -> Void {
            { value in
                if size > 0 { progress(min(0.99, (Double(sent) + Double(count) * value) / Double(size))) }
            }
        }
        let result: Files.FileMetadata
        if size <= Int64(Self.chunkSize) {
            let data = try chunk(Int(size))
            guard (try handle.read(upToCount: 1) ?? Data()).isEmpty else { throw StorageError.fileSystemError("Dropbox upload source changed") }
            result = try await sdkUpload(progress: progressFor(0, data.count)) {
                $0.files.upload(path: physical, mode: writeMode, autorename: false, mute: true, strictConflict: true, input: data)
            }
        } else {
            let first = try chunk(Self.chunkSize)
            let start = try await sdkUpload(progress: progressFor(0, first.count)) {
                $0.files.uploadSessionStart(close: false, input: first)
            }
            guard !start.sessionId.isEmpty else { throw Self.invalidResponse() }
            var offset = Int64(first.count)
            while size - offset > Int64(Self.chunkSize) {
                let bytes = try chunk(Self.chunkSize)
                let cursor = Files.UploadSessionCursor(sessionId: start.sessionId, offset: UInt64(offset))
                _ = try await sdkUpload(progress: progressFor(offset, bytes.count)) {
                    $0.files.uploadSessionAppendV2(cursor: cursor, close: false, input: bytes)
                }
                offset += Int64(bytes.count)
                progress(min(0.99, Double(offset) / Double(size)))
            }
            let final = try chunk(Int(size - offset))
            guard (try handle.read(upToCount: 1) ?? Data()).isEmpty else { throw StorageError.fileSystemError("Dropbox upload source changed") }
            // Only finish publishes bytes; the same strict mode and original
            // revision are carried all the way to this server-side commit.
            let cursor = Files.UploadSessionCursor(sessionId: start.sessionId, offset: UInt64(offset))
            let commit = Files.CommitInfo(path: physical, mode: writeMode, autorename: false, mute: true, strictConflict: true)
            result = try await sdkUpload(progress: progressFor(offset, final.count)) {
                $0.files.uploadSessionFinish(cursor: cursor, commit: commit, input: final)
            }
        }
        let item = try resource(Metadata(result), logical: logical)
        guard !item.isDirectory, item.contentLength == size, let tag = item.etag else {
            throw StorageError.indeterminateMutation("Dropbox upload receipt did not match source")
        }
        try Task.checkCancellation()
        progress(1)
        return tag
    }

    public func downloadFile(path: String, to destinationURL: URL, progress: @escaping (Double) -> Void) async throws {
        _ = try await downloadPinned(path: path, to: destinationURL, expectedETag: nil, maximumBytes: nil, progress: progress)
    }
    public func downloadFile(path: String, to destinationURL: URL, expectedETag: String?,
                             progress: @escaping (Double) -> Void) async throws -> String? {
        try await downloadPinned(path: path, to: destinationURL, expectedETag: expectedETag, maximumBytes: nil, progress: progress)
    }
    public func downloadFile(path: String, to destinationURL: URL, expectedETag: String?, maximumBytes: Int64,
                             progress: @escaping (Double) -> Void) async throws -> String? {
        try await downloadPinned(path: path, to: destinationURL, expectedETag: expectedETag, maximumBytes: maximumBytes, progress: progress)
    }

    private func downloadPayload(path: String, expectedETag: String?, maximumBytes: Int64?,
                                 range: ClosedRange<Int64>?,
                                 progress: @escaping (Double) -> Void) async throws -> (URL, StorageResource, HTTPURLResponse) {
        try await AsyncConcurrencyLimiter.storageDownloads.withPermit {
            try await self.downloadPayloadUnbounded(path: path, expectedETag: expectedETag, maximumBytes: maximumBytes, range: range, progress: progress)
        }
    }

    private func downloadPayloadUnbounded(path: String, expectedETag: String?, maximumBytes: Int64?,
                                 range: ClosedRange<Int64>?,
                                 progress: @escaping (Double) -> Void) async throws -> (URL, StorageResource, HTTPURLResponse) {
        if let maximumBytes, maximumBytes < 0 { throw StorageError.invalidOperation }
        if let expectedETag { _ = try Self.rawRevision(expectedETag) }
        let physical = try nonRootPath(path)
        var request = try await request("download", content: true, args: ["path": physical])
        // Content-download API permits GET plus Range. Pin the response's
        // Dropbox revision, not an HTTP caching ETag or metadata preflight.
        if let range {
            request.httpMethod = "GET"
            request.setValue("bytes=\(range.lowerBound)-\(range.upperBound)", forHTTPHeaderField: "Range")
        }
        let output: (URL, URLResponse)
        do {
            output = try await downloader.download(session: downloadSession, request: request,
                                                   maximumBytes: maximumBytes, progress: progress)
        } catch let error as URLError where error.code == .cancelled && !Task.isCancelled && maximumBytes != nil {
            throw StorageError.invalidOperation
        }
        let (temp, response) = output
        do {
            guard let http = response as? HTTPURLResponse else { throw Self.invalidResponse() }
            if !(200...299).contains(http.statusCode) {
                let handle = try FileHandle(forReadingFrom: temp)
                defer { try? handle.close() }
                let data = try handle.read(upToCount: 1024 * 1024) ?? Data()
                _ = try Self.validate(http, body: data)
                throw Self.invalidResponse()
            }
            if range != nil, http.statusCode == 200 { throw StorageError.notSupported("Dropbox ignored Range") }
            guard http.statusCode == (range == nil ? 200 : 206),
                  http.value(forHTTPHeaderField: "Content-Encoding").map({ $0.lowercased() == "identity" }) ?? true,
                  let header = http.value(forHTTPHeaderField: "Dropbox-API-Result"),
                  let headerData = header.data(using: .utf8) else { throw Self.invalidResponse() }
            let metadata = try Self.decode(Metadata.self, headerData)
            let item = try resource(metadata, logical: path)
            guard !item.isDirectory, let delivered = item.etag else { throw Self.invalidResponse() }
            if let expectedETag, !ContentRevision.sameStrongETag(delivered, expectedETag) { throw Self.preconditionFailure() }
            return (temp, item, http)
        } catch {
            try? FileManager.default.removeItem(at: temp)
            throw error
        }
    }

    private func sdkDownload(path: String, expectedETag: String?, progress: @escaping (Double) -> Void) async throws -> (URL, StorageResource) {
        try await AsyncConcurrencyLimiter.storageDownloads.withPermit {
            try await self.sdkDownloadUnbounded(path: path, expectedETag: expectedETag, progress: progress)
        }
    }

    private func sdkDownloadUnbounded(path: String, expectedETag: String?, progress: @escaping (Double) -> Void) async throws -> (URL, StorageResource) {
        if let expectedETag { _ = try Self.rawRevision(expectedETag) }
        let physical = try nonRootPath(path)
        let sdk = try await sdkClient()
        defer { sdk.shutdown() }
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("dropbox-sdk-" + UUID().uuidString)
        let request = sdk.files.download(path: physical, overwrite: false, destination: temp)
            .progress { progress(min(0.99, max(0, $0.fractionCompleted))) }
        do {
            let (metadata, returnedURL): (Files.FileMetadata, URL) = try await Self.waitSDK(
                register: { request.response(completionHandler: $0) }, cancel: { request.cancel() })
            try Task.checkCancellation()
            guard returnedURL == temp else { throw Self.invalidResponse() }
            let item = try resource(Metadata(metadata), logical: path)
            guard !item.isDirectory, let delivered = item.etag else { throw Self.invalidResponse() }
            if let expectedETag, !ContentRevision.sameStrongETag(delivered, expectedETag) { throw Self.preconditionFailure() }
            return (temp, item)
        } catch {
            try? FileManager.default.removeItem(at: temp)
            if Task.isCancelled { throw CancellationError() }
            if let sdkError = error as? CallError<Files.DownloadError> { throw Self.mapSDKError(sdkError) }
            throw error
        }
    }

    private func downloadPinned(path: String, to destinationURL: URL, expectedETag: String?, maximumBytes: Int64?,
                                progress: @escaping (Double) -> Void) async throws -> String? {
        let temp: URL, item: StorageResource, response: HTTPURLResponse?
        if let maximumBytes {
            // SwiftyDropbox 10.2.4 does not expose a receive-byte ceiling or
            // response headers. Preserve the bounded transport for proof reads.
            let value = try await downloadPayload(path: path, expectedETag: expectedETag,
                                                  maximumBytes: maximumBytes, range: nil, progress: progress)
            (temp, item, response) = (value.0, value.1, value.2)
        } else {
            let value = try await sdkDownload(path: path, expectedETag: expectedETag, progress: progress)
            (temp, item, response) = (value.0, value.1, nil)
        }
        let fm = FileManager.default
        defer { try? fm.removeItem(at: temp) }
        let length = Int64(try temp.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? -1)
        guard length >= 0, length == item.contentLength,
              maximumBytes.map({ length <= $0 }) ?? true,
              response?.value(forHTTPHeaderField: "Content-Length").map({ Int64($0) == length }) ?? true else { throw Self.invalidResponse() }
        try Task.checkCancellation()
        let parent = destinationURL.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        let stage = parent.appendingPathComponent(".clouddrive_dropbox_" + UUID().uuidString)
        defer { try? fm.removeItem(at: stage) }
        do { try fm.moveItem(at: temp, to: stage) }
        catch { try fm.copyItem(at: temp, to: stage) }
        try Task.checkCancellation()
        if fm.fileExists(atPath: destinationURL.path) { _ = try fm.replaceItemAt(destinationURL, withItemAt: stage) }
        else { try fm.moveItem(at: stage, to: destinationURL) }
        progress(1)
        return item.etag
    }
    public func downloadRange(path: String, range: ClosedRange<Int64>, expectedETag: String?) async throws -> Data {
        guard range.lowerBound >= 0, range.upperBound < Int64.max,
              range.upperBound - range.lowerBound < 32 * 1024 * 1024 else { throw StorageError.invalidOperation }
        let length = range.upperBound - range.lowerBound + 1
        let (temp, item, http) = try await downloadPayload(path: path, expectedETag: expectedETag,
                                                           maximumBytes: length, range: range, progress: { _ in })
        defer { try? FileManager.default.removeItem(at: temp) }
        guard let contentRange = http.value(forHTTPHeaderField: "Content-Range"),
              contentRange.hasPrefix("bytes ") else { throw Self.invalidResponse() }
        let parts = contentRange.dropFirst(6).split(separator: "/")
        guard parts.count == 2, let total = Int64(parts[1]), total == item.contentLength, total > 0 else { throw Self.invalidResponse() }
        let bounds = parts[0].split(separator: "-")
        guard bounds.count == 2, let start = Int64(bounds[0]), let end = Int64(bounds[1]),
              start == range.lowerBound, end >= start, end == min(range.upperBound, total - 1) else { throw Self.invalidResponse() }
        let size = Int64(try temp.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? -1)
        guard size == end - start + 1, size <= length,
              http.value(forHTTPHeaderField: "Content-Length").map({ Int64($0) == size }) ?? true else { throw Self.invalidResponse() }
        try Task.checkCancellation()
        return try Data(contentsOf: temp)
    }

    // Dropbox content_hash is SHA256 of the concatenated per-4MiB SHA256
    // digests. The server provides it in the same metadata as the revision.
    public func verifyUploadedContent(localURL: URL, remotePath: String) async throws -> String? {
        let physical = try nonRootPath(remotePath)
        let remote = try await sdkRPC { $0.files.getMetadata(path: physical) }
        let metadata = Metadata(remote)
        let item = try resource(metadata, logical: remotePath)
        guard !item.isDirectory, let tag = item.etag, let remoteHash = metadata.contentHash,
              remoteHash.utf8.count == 64 else { return nil }
        let handle = try FileHandle(forReadingFrom: localURL)
        defer { try? handle.close() }
        var hash = SHA256()
        var total: Int64 = 0
        while true {
            try Task.checkCancellation()
            var block = Data()
            let limit = 4 * 1024 * 1024
            while block.count < limit {
                let next = try handle.read(upToCount: limit - block.count) ?? Data()
                if next.isEmpty { break }
                block.append(next)
            }
            if block.isEmpty { break }
            total += Int64(block.count)
            hash.update(data: Data(SHA256.hash(data: block)))
        }
        let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
        guard total == item.contentLength, digest == remoteHash else { return nil }
        return tag
    }
}

// MARK: - Managed encrypted namespace qualification primitives
extension DropboxStorageClient {
    private func requireCooperatingNamespace() throws {
        guard cooperatingNamespace else { throw StorageError.notSupported("Dropbox managed operations require an isolated cooperating namespace") }
    }

    /// Create-only folder reservation; unlike createDirectory, a conflict is
    /// never absorbed, even if the existing collection looks empty.
    public func createManagedMoveWrapperIfAbsent(path: String) async throws {
        try requireCooperatingNamespace()
        let physical = try nonRootPath(path)
        let parent = (try Self.canonicalPath(path) as NSString).deletingLastPathComponent
        guard let parentResource = try await currentResource(path: parent), parentResource.isDirectory,
              try await currentResource(path: path) == nil else { throw Self.preconditionFailure() }
        let receipt = try await sdkRPC { $0.files.createFolderV2(path: physical, autorename: false) }
        guard try resource(Metadata(receipt.metadata), logical: path).isDirectory,
              let observed = try await exactSDKMetadata(path: path) as? Files.FolderMetadata,
              observed.id == receipt.metadata.id,
              try await listDirectoryPhysicalMetadata(path: path).isEmpty else {
            throw StorageError.indeterminateMutation("Dropbox exclusive folder receipt not verified")
        }
    }

    private func exactFolder(path: String) async throws -> Files.FolderMetadata? {
        guard let found = try await exactSDKMetadata(path: path) else { return nil }
        guard let folder = found as? Files.FolderMetadata, folder.id.hasPrefix("id:"), folder.id.count > 3 else {
            throw Self.preconditionFailure()
        }
        return folder
    }

    private func requireEmptyFolder(path: String, folderID: String) async throws {
        guard let folder = try await exactFolder(path: path), folder.id == folderID,
              try await listDirectoryPhysicalMetadata(path: path).isEmpty,
              let final = try await exactFolder(path: path), final.id == folderID else {
            throw StorageError.indeterminateMutation("Dropbox folder changed or is not physically empty")
        }
    }

    /// The Dropbox API has no non-recursive folder unlink. Revalidate exact
    /// identity and complete emptiness immediately before deleting by stable ID.
    /// This is safe only under the cooperating single-writer namespace rule;
    /// it is not an atomic rmdir and is never a claim about arbitrary writers.
    private func deleteEmptyExactFolder(path: String, folderID: String) async throws {
        try requireCooperatingNamespace()
        _ = try nonRootPath(path)
        guard folderID.hasPrefix("id:"), folderID.count > 3 else { throw Self.invalidResponse() }
        try await requireEmptyFolder(path: path, folderID: folderID)
        try Task.checkCancellation()
        let result = try await sdkRPC { $0.files.deleteV2(path: folderID) }
        guard let deleted = result.metadata as? Files.FolderMetadata, deleted.id == folderID,
              try resource(Metadata(deleted), logical: path).isDirectory,
              try await currentResource(path: path) == nil else {
            throw StorageError.indeterminateMutation("Dropbox exact empty-folder deletion not verified")
        }
    }

    private func verifyPinnedSource(path: String, revision: String, maximum: Int64?) async throws -> StorageResource {
        _ = try Self.rawRevision(revision)
        guard let source = try await currentResource(path: path), !source.isDirectory,
              ContentRevision.sameStrongETag(source.etag, revision),
              maximum.map({ source.contentLength <= $0 }) ?? true else { throw Self.preconditionFailure() }
        return source
    }

    /// Produce an exclusive destination from a complete revision-pinned byte
    /// snapshot, and independently verify the committed revision+content hash.
    private func publishPinnedFile(from source: String, to target: String, revision: String,
                                   maximum: Int64?) async throws -> String {
        try requireCooperatingNamespace()
        let from = try nonRootPath(source), to = try nonRootPath(target)
        guard from.lowercased() != to.lowercased(), try await currentResource(path: target) == nil else { throw Self.preconditionFailure() }
        let original = try await verifyPinnedSource(path: source, revision: revision, maximum: maximum)
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("dropbox-pinned-copy-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        let delivered = try await downloadFile(path: source, to: temp, expectedETag: revision,
                                               maximumBytes: original.contentLength) { _ in }
        guard ContentRevision.sameStrongETag(delivered, revision),
              try await verifyPinnedSource(path: source, revision: revision, maximum: maximum).contentLength == original.contentLength else {
            throw Self.preconditionFailure()
        }
        let receipt: String?
        do {
            receipt = try await uploadFile(localURL: temp, to: target, mode: .createIfAbsent) { _ in }
        } catch {
            if StorageContentVerification.mayHaveCommitted(error) || error is CancellationError {
                throw StorageError.indeterminateMutation("Dropbox target publication may have committed; source retained")
            }
            throw error
        }
        do {
            guard let tag = receipt, let verified = try await verifyUploadedContent(localURL: temp, remotePath: target),
                  ContentRevision.sameStrongETag(tag, verified) else {
                throw StorageError.indeterminateMutation("Dropbox target byte receipt not verified; source retained")
            }
            return tag
        } catch {
            // A successful upload response is already a committed mutation,
            // including when independent observation fails due to network/auth.
            throw StorageError.indeterminateMutation("Dropbox target publication receipt awaits independent proof; source retained")
        }
    }

    public func copyVerifiedSource(from sourcePath: String, to destinationPath: String, sourceETag: String?) async throws -> String? {
        try requireCooperatingNamespace()
        guard let resource = try await currentResource(path: sourcePath), !resource.isDirectory,
              let revision = sourceETag ?? resource.etag else { throw Self.preconditionFailure() }
        return try await publishPinnedFile(from: sourcePath, to: destinationPath, revision: revision, maximum: nil)
    }

    private func movePinnedFile(from source: String, to target: String, revision: String, maximum: Int64?) async throws -> String {
        let targetTag = try await publishPinnedFile(from: source, to: target, revision: revision, maximum: maximum)
        do {
            _ = try await verifyPinnedSource(path: source, revision: revision, maximum: maximum)
            guard let targetResource = try await currentResource(path: target),
                  ContentRevision.sameStrongETag(targetResource.etag, targetTag) else {
                throw StorageError.indeterminateMutation("Dropbox copied target changed; source retained")
            }
            try Task.checkCancellation()
            try await delete(path: source, expectedETag: revision)
            guard try await currentResource(path: source) == nil,
                  let targetResource = try await currentResource(path: target),
                  ContentRevision.sameStrongETag(targetResource.etag, targetTag) else {
                throw StorageError.indeterminateMutation("Dropbox copy/delete outcome not verified")
            }
        } catch {
            // Target is already published. Never downgrade to another source
            // generation or remove the target to conceal a partial migration.
            throw StorageError.indeterminateMutation("Dropbox target committed; source removal requires reconciliation")
        }
        return targetTag
    }

    private func directoryPlanBytes(source: String, target: String, revision: String) throws -> Data {
        _ = try Self.rawRevision(revision)
        guard try nonRootPath(source).lowercased() != nonRootPath(target).lowercased(),
              source.hasSuffix("/dir.c9r"), target.hasSuffix("/dir.c9r") else { throw StorageError.invalidOperation }
        return try JSONEncoder().encode([source, target, revision])
    }
    private func acquireDirectoryPlan(source: String, target: String, revision: String, transactionPath: String) async throws -> String {
        try requireCooperatingNamespace()
        let bytes = try directoryPlanBytes(source: source, target: target, revision: revision)
        _ = try await verifyPinnedSource(path: source, revision: revision, maximum: 64)
        if try await currentResource(path: transactionPath) == nil {
            guard try await currentResource(path: target) == nil else { throw Self.preconditionFailure() }
        }
        let tag = try await reserveManagedFileMovePlan(path: transactionPath, contents: bytes)
        guard try await verifyManagedFileMovePlan(path: transactionPath, contents: bytes, expectedETag: tag) else {
            throw StorageError.indeterminateMutation("Dropbox directory-pointer plan ownership changed")
        }
        _ = try await verifyPinnedSource(path: source, revision: revision, maximum: 64)
        return tag
    }
    public func prepareDirectoryPointerMove(from source: String, to destination: String, expectedETag: String,
                                            transactionPath: String) async throws {
        _ = try await acquireDirectoryPlan(source: source, target: destination, revision: expectedETag, transactionPath: transactionPath)
    }
    public func moveDirectoryPointer(from source: String, to destination: String, expectedETag: String,
                                     transactionPath: String) async throws {
        let planTag = try await acquireDirectoryPlan(source: source, target: destination, revision: expectedETag,
                                                    transactionPath: transactionPath)
        let bytes = try directoryPlanBytes(source: source, target: destination, revision: expectedETag)
        guard try await verifyManagedFileMovePlan(path: transactionPath, contents: bytes, expectedETag: planTag) else {
            throw StorageError.indeterminateMutation("Dropbox directory-pointer plan ownership changed")
        }
        if let target = try await currentResource(path: destination) {
            // A lost response may have left an exact copied directory pointer.
            // Adopt only under an exact persisted source plan and verified bytes.
            guard !target.isDirectory, target.contentLength <= 64, let targetTag = target.etag else {
                throw StorageError.indeterminateMutation("Dropbox directory destination conflicts with plan")
            }
            let original = try await verifyPinnedSource(path: source, revision: expectedETag, maximum: 64)
            let temp = FileManager.default.temporaryDirectory.appendingPathComponent("dropbox-directory-pointer-" + UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: temp) }
            let delivered = try await downloadFile(path: source, to: temp, expectedETag: expectedETag,
                                                   maximumBytes: original.contentLength) { _ in }
            guard ContentRevision.sameStrongETag(delivered, expectedETag),
                  ContentRevision.sameStrongETag(try await verifyUploadedContent(localURL: temp, remotePath: destination), targetTag),
                  try await verifyManagedFileMovePlan(path: transactionPath, contents: bytes, expectedETag: planTag) else {
                throw StorageError.indeterminateMutation("Dropbox directory pointer differs; both retained")
            }
            do { try await delete(path: source, expectedETag: expectedETag) }
            catch { throw StorageError.indeterminateMutation("Dropbox pointer source deletion uncertain; plan retained") }
            guard try await currentResource(path: source) == nil,
                  let received = try await currentResource(path: destination),
                  ContentRevision.sameStrongETag(received.etag, targetTag) else {
                throw StorageError.indeterminateMutation("Dropbox pointer relocation result unverified")
            }
        } else {
            _ = try await movePinnedFile(from: source, to: destination, revision: expectedETag, maximum: 64)
        }
        // The universal vault operation verifies the directory UUID and removes
        // its old wrapper before calling finishDirectoryPointerMove.
    }
    public func finishDirectoryPointerMove(from source: String, to destination: String, transactionPath: String) async throws {
        try requireCooperatingNamespace()
        guard let plan = try await currentResource(path: transactionPath) else { return }
        guard !plan.isDirectory, plan.contentLength > 0, plan.contentLength <= 8192,
              let revision = plan.etag else { throw StorageError.indeterminateMutation("Dropbox pointer plan invalid") }
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("dropbox-pointer-plan-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        let delivered = try await downloadFile(path: transactionPath, to: temp, expectedETag: revision,
                                               maximumBytes: plan.contentLength) { _ in }
        let bytes = try Data(contentsOf: temp)
        let fields = try JSONDecoder().decode([String].self, from: bytes)
        guard ContentRevision.sameStrongETag(delivered, revision), fields.count == 3,
              fields[0] == source, fields[1] == destination,
              try directoryPlanBytes(source: source, target: destination, revision: fields[2]) == bytes,
              try await currentResource(path: source) == nil,
              let target = try await currentResource(path: destination), !target.isDirectory, target.contentLength <= 64 else {
            throw StorageError.indeterminateMutation("Dropbox directory pointer plan cannot be retired")
        }
        try await releaseManagedFileMovePlan(path: transactionPath, contents: bytes, expectedETag: revision)
    }

    private struct CleanupOwner: Codable, Equatable {
        let source: String
        let stage: String
        let folderID: String
    }
    private func cleanupOwnerPath(_ stage: String) -> String { stage + ".dropbox-owner" }

    public func isExternalCleanupStageClear(path: String, knownUnusedByAcceptedDriver: Bool) async throws -> Bool {
        // A crash may leave only the ownership witness after the stage is gone.
        // It is still an outstanding cleanup, not a confirmed absence.
        guard try await currentResource(path: path) == nil else { return false }
        return try await currentResource(path: cleanupOwnerPath(path)) == nil
    }
    private func readCleanupOwner(_ markerPath: String) async throws -> (CleanupOwner, String)? {
        guard let found = try await currentResource(path: markerPath) else { return nil }
        guard !found.isDirectory, found.contentLength > 0, found.contentLength <= 8192, let tag = found.etag else {
            throw StorageError.indeterminateMutation("Dropbox cleanup ownership witness invalid")
        }
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("dropbox-cleanup-owner-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        let returned = try await downloadFile(path: markerPath, to: temp, expectedETag: tag,
                                              maximumBytes: found.contentLength) { _ in }
        guard ContentRevision.sameStrongETag(returned, tag) else {
            throw StorageError.indeterminateMutation("Dropbox cleanup ownership witness changed")
        }
        guard let owner = try? JSONDecoder().decode(CleanupOwner.self, from: Data(contentsOf: temp)) else {
            throw StorageError.indeterminateMutation("Dropbox cleanup ownership witness malformed")
        }
        return (owner, tag)
    }
    private func moveFolderExactly(from source: String, to target: String, folderID: String) async throws {
        guard let original = try await exactFolder(path: source), original.id == folderID,
              try await currentResource(path: target) == nil else { throw Self.preconditionFailure() }
        let physical = try nonRootPath(target)
        let receipt = try await sdkRPC { $0.files.moveV2(fromPath: folderID, toPath: physical,
            allowSharedFolder: false, autorename: false, allowOwnershipTransfer: false) }
        guard let moved = receipt.metadata as? Files.FolderMetadata, moved.id == folderID,
              try resource(Metadata(moved), logical: target).isDirectory,
              try await currentResource(path: source) == nil,
              let exactTarget = try await exactFolder(path: target), exactTarget.id == folderID else {
            throw StorageError.indeterminateMutation("Dropbox folder relocation identity unverified")
        }
    }
    /// Quarantine an exact empty folder in a caller-owned external transaction
    /// path, then inspect it there. Ownership witness survives a lost response.
    /// Never adopt an unexpected stage; never recursively delete unknown data.
    public func removeEmptyDirectory(path: String, stagingPath: String) async throws {
        try requireCooperatingNamespace()
        let from = try nonRootPath(path), to = try nonRootPath(stagingPath)
        guard from.lowercased() != to.lowercased(), !to.lowercased().hasPrefix(from.lowercased() + "/"),
              stagingPath.split(separator: "/").contains(".clouddrive-transactions") else { throw StorageError.invalidOperation }
        let marker = cleanupOwnerPath(stagingPath)
        var source = try await exactFolder(path: path)
        var stage = try await exactFolder(path: stagingPath)
        var witness = try await readCleanupOwner(marker)
        if witness == nil {
            guard stage == nil else { throw StorageError.indeterminateMutation("Dropbox cleanup stage lacks ownership witness; retained") }
            guard let original = source else { return }
            try await requireEmptyFolder(path: path, folderID: original.id)
            let owner = CleanupOwner(source: path, stage: stagingPath, folderID: original.id)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let bytes = try encoder.encode(owner)
            let tag = try await reserveManagedFileMovePlan(path: marker, contents: bytes)
            guard let recorded = try await readCleanupOwner(marker), recorded.0 == owner,
                  ContentRevision.sameStrongETag(recorded.1, tag) else {
                throw StorageError.indeterminateMutation("Dropbox cleanup ownership reservation unverified")
            }
            witness = recorded
        }
        guard let (owner, tag) = witness, owner.source == path, owner.stage == stagingPath,
              owner.folderID.hasPrefix("id:"), owner.folderID.count > 3 else {
            throw StorageError.indeterminateMutation("Dropbox cleanup plan belongs to another folder")
        }
        source = try await exactFolder(path: path)
        stage = try await exactFolder(path: stagingPath)
        if source != nil && stage != nil {
            throw StorageError.indeterminateMutation("Dropbox cleanup source and stage both occupied; retained")
        }
        if let source {
            guard source.id == owner.folderID else { throw StorageError.indeterminateMutation("Dropbox cleanup source replaced") }
            try await requireEmptyFolder(path: path, folderID: owner.folderID)
            try await moveFolderExactly(from: path, to: stagingPath, folderID: owner.folderID)
            guard let relocated = try await exactFolder(path: stagingPath), relocated.id == owner.folderID else {
                throw StorageError.indeterminateMutation("Dropbox cleanup stage disappeared after relocation")
            }
            stage = relocated
        }
        if let stage {
            guard stage.id == owner.folderID else { throw StorageError.indeterminateMutation("Dropbox cleanup stage replaced") }
            let children = try await listDirectoryPhysicalMetadata(path: stagingPath)
            if !children.isEmpty {
                // Unexpected members raced with quarantine. Restore the exact
                // folder only to a free original path; otherwise retain it in
                // stage for user reconciliation. No child is ever deleted.
                if try await currentResource(path: path) == nil {
                    try await moveFolderExactly(from: stagingPath, to: path, folderID: owner.folderID)
                }
                throw StorageError.indeterminateMutation("Dropbox cleanup found unexpected children; retained")
            }
            try await deleteEmptyExactFolder(path: stagingPath, folderID: owner.folderID)
        }
        guard try await currentResource(path: path) == nil,
              try await currentResource(path: stagingPath) == nil,
              let final = try await readCleanupOwner(marker), final.0 == owner,
              ContentRevision.sameStrongETag(final.1, tag) else {
            throw StorageError.indeterminateMutation("Dropbox cleanup completion not proven")
        }
        try await delete(path: marker, expectedETag: tag)
        guard try await currentResource(path: marker) == nil else {
            throw StorageError.indeterminateMutation("Dropbox cleanup ownership witness retirement unverified")
        }
    }
}
