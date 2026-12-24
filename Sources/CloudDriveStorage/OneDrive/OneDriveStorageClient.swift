import Foundation
import CloudDriveContracts

/// Microsoft Graph v1.0 adapter. The caller supplies a refresh-capable access
/// token source; neither the token nor preauthenticated transfer URLs are stored
/// in this client. Production encrypted-vault qualification is deliberately off.
public final class OneDriveStorageClient: StorageClient {
    private let accessToken: @Sendable () async throws -> String
    private let rootPath: String
    let session: URLSession
    let downloadSession: URLSession
    let downloadCoordinator: WebDAVDownloadCoordinator

    public init(accessToken: @escaping @Sendable () async throws -> String,
                rootPath: String = "/", session: URLSession = .shared) {
        self.accessToken = accessToken
        self.rootPath = rootPath
        let configuration = session.configuration
        configuration.httpAdditionalHeaders = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
        let coordinator = WebDAVDownloadCoordinator(allowsRedirects: false)
        self.downloadCoordinator = coordinator
        self.downloadSession = URLSession(configuration: configuration, delegate: coordinator, delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel(); downloadSession.invalidateAndCancel() }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    // Graph documents conditional DELETE and PATCH. The final byte commit of an
    // upload session does not promise conditional replacement, and downloadUrl
    // does not document a revision-pinned read. Never advertise those as safe.
    public var requiresETagForUpdate: Bool { true }
    public var requiresVersionedFileDelete: Bool { true }
    public var requiresVerifiedDirectoryDeleteAdmission: Bool { true }
    public var capabilities: StorageCapabilities {
        StorageCapabilities(supportsServerSideMove: true,
                            maxUploadFileSize: 250_000_000_000,
                            preferredSliceSize: 10 * 1024 * 1024)
    }

    struct Facet: Decodable {}
    struct FileFacet: Decodable { let mimeType: String? }
    struct ParentReference: Decodable { let id: String? }
    struct Item: Decodable {
        let id: String
        let name: String
        let size: Int64?
        let eTag: String?
        let createdDateTime: String?
        let lastModifiedDateTime: String?
        let file: FileFacet?
        let folder: Facet?
        let remoteItem: Facet?
        let package: Facet?
        let parentReference: ParentReference?
        let downloadURL: String?

        enum CodingKeys: String, CodingKey {
            case id, name, size, eTag, createdDateTime, lastModifiedDateTime, file, folder, remoteItem, package, parentReference
            case downloadURL = "@microsoft.graph.downloadUrl"
        }

        var revision: String? {
            // Only accept the actual strong wire-format validator returned by Graph.
            try? StorageContentVerification.mutationETag(eTag, required: true)
        }

        func resource(path: String) throws -> StorageResource {
            guard !id.isEmpty, id != ".", id != "..", remoteItem == nil, package == nil, (folder != nil) != (file != nil),
                  folder != nil || (size ?? -1) >= 0 else {
                throw StorageError.notSupported("OneDrive item is not a regular file or folder")
            }
            return StorageResource(path: path, displayName: name, isDirectory: folder != nil,
                                   contentLength: folder != nil ? 0 : (size ?? 0), contentType: file?.mimeType,
                                   creationDate: OneDriveStorageClient.parseDate(createdDateTime),
                                   lastModified: OneDriveStorageClient.parseDate(lastModifiedDateTime),
                                   etag: revision)
        }
    }

    private struct Page: Decodable {
        let value: [Item]
        let nextLink: String?
        enum CodingKeys: String, CodingKey {
            case value
            case nextLink = "@odata.nextLink"
        }
    }

    private struct ErrorBody: Decodable {
        struct Detail: Decodable { let code: String }
        let error: Detail
    }

    private static func parseDate(_ string: String?) -> Date? {
        guard let string else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: string) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: string)
    }

    static let origin = "https://graph.microsoft.com/v1.0"
    // RFC 3986 unreserved characters only, segment-by-segment. A filename
    // containing '#' or '%' cannot inject a query, fragment or Graph path.
    static func encode(_ segment: String) -> String {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        return segment.addingPercentEncoding(withAllowedCharacters: allowed)!
    }

    static func components(_ path: String) throws -> [String] {
        let parts = path.split(separator: "/").map(String.init)
        guard parts.allSatisfy({ $0 != "." && $0 != ".." && !$0.contains("\\") &&
            !$0.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) }) else {
            throw StorageError.invalidOperation
        }
        return parts
    }

    static func logicalPath(_ parts: [String]) -> String { "/" + parts.joined(separator: "/") }

    /// OneDrive's case-insensitive namespace must never be used to recopy a
    /// directory into its own descendants (including a casing alias). A
    /// case-only rename is a separate, unqualified operation, not a move to
    /// a newly absent destination.
    static func isSameOrDescendant(_ target: [String], of source: [String]) -> Bool {
        target.count >= source.count && zip(target, source).allSatisfy {
            $0.0.compare($0.1, options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX")) == .orderedSame
        }
    }

    func physicalParts(_ path: String) throws -> [String] {
        try Self.components(rootPath) + Self.components(path)
    }

    static func pathAddress(_ parts: [String]) -> String {
        parts.isEmpty ? "/me/drive/root" : "/me/drive/root:/" + parts.map(encode).joined(separator: "/")
    }

    static func itemAddress(_ id: String) -> String { "/me/drive/items/" + encode(id) }

    static func requireHTTPS(_ url: URL?) throws -> URL {
        guard let url, url.scheme?.lowercased() == "https", url.host != nil,
              url.port == nil || url.port == 443, url.user == nil, url.password == nil,
              url.fragment == nil else {
            throw StorageError.serverError(statusCode: 502, message: "OneDrive invalid service URL")
        }
        return url
    }

    static func graphURL(_ address: String) throws -> URL {
        try requireGraphURL(URL(string: origin + address))
    }

    static func requireGraphURL(_ url: URL?) throws -> URL {
        let safe = try requireHTTPS(url)
        guard safe.host?.lowercased() == "graph.microsoft.com",
              safe.path.hasPrefix("/v1.0/") else {
            throw StorageError.serverError(statusCode: 502, message: "OneDrive invalid Graph URL")
        }
        return safe
    }

    func graphRequest(_ url: URL, method: String = "GET", body: Data? = nil) async throws -> URLRequest {
        let graph = try Self.requireGraphURL(url)
        let token = try await accessToken()
        guard !token.isEmpty, !token.unicodeScalars.contains(where: { $0.value < 33 || $0.value > 126 }) else {
            throw StorageError.authenticationFailed
        }
        var request = URLRequest(url: graph)
        request.httpMethod = method
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return request
    }

    static func signedRequest(_ url: URL, method: String = "GET") throws -> URLRequest {
        var request = URLRequest(url: try requireHTTPS(url))
        request.httpMethod = method
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        return request
    }

    func response(_ request: URLRequest, accepted: Set<Int> = [200]) async throws -> (Data, HTTPURLResponse) {
        try Task.checkCancellation()
        // Reject oversized metadata and chunk replies; never copy server
        // response bodies or signed transfer URLs into logs.
        let (data, raw): (Data, URLResponse)
        do {
            (data, raw) = try await session.data(for: request)
        } catch {
            if Task.isCancelled { throw CancellationError() }
            if request.httpMethod != "GET" {
                throw StorageError.indeterminateMutation("OneDrive request outcome could not be verified")
            }
            if (error as? URLError)?.code == .timedOut {
                throw StorageError.networkError("OneDrive request timed out")
            }
            throw StorageError.networkError("OneDrive request did not complete")
        }
        guard let http = raw as? HTTPURLResponse else { throw StorageError.networkError("Invalid OneDrive response") }
        try Self.checkStatus(http, data: data, accepted: accepted)
        guard data.count <= 16 * 1024 * 1024 else {
            throw StorageError.serverError(statusCode: 502, message: "OneDrive response too large")
        }
        return (data, http)
    }

    static func checkStatus(_ response: HTTPURLResponse, data: Data = Data(), accepted: Set<Int>) throws {
        guard !accepted.contains(response.statusCode) else { return }
        if let throttle = StorageRetryAdvice.throttledResponse(response) { throw throttle }
        switch response.statusCode {
        case 401: throw StorageError.authenticationFailed
        case 403: throw StorageError.permissionDenied
        case 404: throw StorageError.notFound
        case 409:
            if (try? JSONDecoder().decode(ErrorBody.self, from: data))?.error.code == "nameAlreadyExists" {
                throw StorageError.serverError(statusCode: 412, message: "OneDrive destination already exists")
            }
            fallthrough
        default:
            throw StorageError.serverError(statusCode: response.statusCode, message: "OneDrive request rejected")
        }
    }

    static func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        do { return try JSONDecoder().decode(type, from: data) }
        catch { throw StorageError.serverError(statusCode: 502, message: "Invalid OneDrive metadata") }
    }

    func metadata(_ parts: [String], includeDownloadURL: Bool = false) async throws -> Item {
        let suffix = includeDownloadURL
            ? "?$select=id,name,size,eTag,file,folder,remoteItem,package,parentReference,createdDateTime,lastModifiedDateTime,%40microsoft.graph.downloadUrl"
            : ""
        let request = try await graphRequest(Self.graphURL(Self.pathAddress(parts) + suffix))
        let (data, _) = try await response(request)
        let item = try Self.decode(Item.self, data)
        if let wanted = parts.last, !item.name.utf8.elementsEqual(wanted.utf8) {
            throw StorageError.serverError(statusCode: 412, message: "OneDrive path does not match exact item name")
        }
        _ = try item.resource(path: Self.logicalPath(parts))
        return item
    }

    func existing(_ parts: [String]) async throws -> Item? {
        do { return try await metadata(parts) }
        catch StorageError.notFound { return nil }
    }

    public func currentResource(path: String) async throws -> StorageResource? {
        guard let item = try await existing(physicalParts(path)) else { return nil }
        return try item.resource(path: Self.logicalPath(Self.components(path)))
    }

    public func exists(path: String) async throws -> Bool { try await currentResource(path: path) != nil }

    public func listDirectory(path: String) async throws -> [StorageResource] {
        let parts = try Self.components(path)
        let parent = try await metadata(physicalParts(path))
        guard parent.folder != nil else { throw StorageError.invalidOperation }
        var next: URL? = try Self.graphURL(Self.itemAddress(parent.id) + "/children")
        var seen = Set<URL>()
        var names = Set<String>()
        var ids = Set<String>()
        var result: [StorageResource] = []
        while let pageURL = next {
            guard seen.insert(pageURL).inserted else {
                throw StorageError.serverError(statusCode: 502, message: "OneDrive repeated pagination cursor")
            }
            let (data, _) = try await response(graphRequest(pageURL))
            let page = try Self.decode(Page.self, data)
            for item in page.value {
                let folded = item.name.folding(options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
                guard try Self.components(item.name) == [item.name], names.insert(folded).inserted,
                      ids.insert(item.id).inserted else {
                    throw StorageError.serverError(statusCode: 502, message: "OneDrive ambiguous directory listing")
                }
                result.append(try item.resource(path: Self.logicalPath(parts + [item.name])))
            }
            if let link = page.nextLink { next = try Self.requireGraphURL(URL(string: link)) }
            else { next = nil }
        }
        return result
    }

    func createFolder(_ parts: [String], exclusive: Bool) async throws {
        guard let name = parts.last else { throw StorageError.invalidOperation }
        let parent = try await metadata(Array(parts.dropLast()))
        guard parent.folder != nil else { throw StorageError.invalidOperation }
        let body = try JSONSerialization.data(withJSONObject: [
            "name": name, "folder": [:], "@microsoft.graph.conflictBehavior": "fail"
        ])
        let request = try await graphRequest(Self.graphURL(Self.itemAddress(parent.id) + "/children"), method: "POST", body: body)
        do {
            let (data, _) = try await response(request, accepted: [201])
            let item = try Self.decode(Item.self, data)
            guard item.name.utf8.elementsEqual(name.utf8), item.folder != nil, item.remoteItem == nil,
                  item.parentReference?.id.map({ $0 == parent.id }) ?? true else {
                throw StorageError.indeterminateMutation("OneDrive folder creation returned an unexpected item")
            }
        } catch let error as StorageError where error.isPreconditionFailure && !exclusive {
            guard let item = try await existing(parts), item.folder != nil else { throw error }
        }
    }

    public func createDirectory(path: String) async throws {
        let root = try Self.components(rootPath)
        let pathParts = try Self.components(path)
        // Do not create or mutate the configured root as a side effect.
        guard try await metadata(root).folder != nil else { throw StorageError.invalidOperation }
        var parts = root
        for name in pathParts {
            parts.append(name)
            if let item = try await existing(parts) {
                guard item.folder != nil else { throw StorageError.invalidOperation }
            } else {
                try await createFolder(parts, exclusive: false)
            }
        }
    }

    public func delete(path: String) async throws { try await delete(path: path, expectedETag: nil) }

    public func delete(path: String, expectedETag: String?) async throws {
        guard !(try Self.components(path)).isEmpty else { throw StorageError.invalidOperation }
        // An already-absent path is an idempotent deletion success, matching
        // the other raw filesystem adapters. An explicitly supplied malformed
        // revision remains an error even on an absent path.
        let requested = try StorageContentVerification.mutationETag(expectedETag, required: false)
        let physical = try physicalParts(path)
        guard let item = try await existing(physical) else { return }

        // Use the current revision for basic explicit deletes as well; supplied
        // accepted revisions may never silently be replaced with a fresh one.
        let expected = try StorageContentVerification.mutationETag(requested ?? item.revision, required: true)
        guard expected == item.revision else {
            throw StorageError.serverError(statusCode: 412, message: "OneDrive delete source revision changed")
        }
        var request = try await graphRequest(Self.graphURL(Self.itemAddress(item.id)), method: "DELETE")
        request.setValue(expected, forHTTPHeaderField: "If-Match")
        do { _ = try await response(request, accepted: [204]) }
        catch StorageError.notFound { /* original ID may already be absent */ }

        // Graph's DELETE moves the item to the provider recycle bin. Confirm
        // active path absence, not physical purging of all server-side copies.
        // Never issue another DELETE against a newly-created item at that path.
        do {
            guard try await existing(physical) == nil else {
                throw StorageError.indeterminateMutation("OneDrive delete path remains present")
            }
        } catch {
            throw StorageError.indeterminateMutation("OneDrive delete path absence could not be verified")
        }
    }

    public func move(from sourcePath: String, to destinationPath: String) async throws {
        _ = try await moveWithRevision(from: sourcePath, to: destinationPath, expectedETag: nil)
    }

    public func move(from sourcePath: String, to destinationPath: String, expectedETag: String?) async throws {
        _ = try await moveWithRevision(from: sourcePath, to: destinationPath, expectedETag: expectedETag)
    }

    public func moveWithRevision(from sourcePath: String, to destinationPath: String, expectedETag: String?) async throws -> String? {
        let source = try Self.components(sourcePath), target = try Self.components(destinationPath)
        if source.count == target.count, source != target, Self.isSameOrDescendant(target, of: source) {
            throw StorageError.notSupported("OneDrive case-only rename is not qualified")
        }
        guard !source.isEmpty, !target.isEmpty, !Self.isSameOrDescendant(target, of: source),
              let name = target.last else {
            throw StorageError.invalidOperation
        }
        let item = try await metadata(physicalParts(sourcePath))
        let expected = try StorageContentVerification.mutationETag(expectedETag ?? item.revision, required: true)
        guard item.revision == expected else {
            throw StorageError.serverError(statusCode: 412, message: "OneDrive move source revision changed")
        }
        // Graph PATCH moves by ID and rejects name conflicts; preflight is only
        // an early rejection, never an assertion of atomic destination locking.
        guard try await existing(physicalParts(destinationPath)) == nil else {
            throw StorageError.serverError(statusCode: 412, message: "OneDrive move destination already exists")
        }
        let parent = try await metadata(physicalParts(Self.logicalPath(Array(target.dropLast()))))
        guard parent.folder != nil else { throw StorageError.invalidOperation }
        let body = try JSONSerialization.data(withJSONObject: [
            "name": name, "parentReference": ["id": parent.id]
        ])
        var request = try await graphRequest(Self.graphURL(Self.itemAddress(item.id)), method: "PATCH", body: body)
        request.setValue(expected, forHTTPHeaderField: "If-Match")
        let (data, _) = try await response(request)
        do {
            let updated = try Self.decode(Item.self, data)
            guard updated.id == item.id, updated.name.utf8.elementsEqual(name.utf8),
                  updated.parentReference?.id == parent.id,
                  (updated.folder != nil) == (item.folder != nil),
                  updated.remoteItem == nil, updated.package == nil,
                  try await existing(physicalParts(sourcePath)) == nil,
                  let destination = try await existing(physicalParts(destinationPath)),
                  destination.id == item.id, destination.name.utf8.elementsEqual(name.utf8),
                  (destination.folder != nil) == (item.folder != nil) else {
                throw StorageError.indeterminateMutation("OneDrive move result differs from accepted item")
            }
            if let returned = updated.revision, destination.revision != returned {
                throw StorageError.indeterminateMutation("OneDrive moved revision changed")
            }
            return updated.revision
        } catch {
            throw StorageError.indeterminateMutation("OneDrive move result could not be verified")
        }
    }

    public func remoteFileProbe(path: String) async throws -> (size: Int64, etag: String?)? {
        guard let resource = try await currentResource(path: path), !resource.isDirectory else { return nil }
        return (resource.contentLength, resource.etag)
    }
}
