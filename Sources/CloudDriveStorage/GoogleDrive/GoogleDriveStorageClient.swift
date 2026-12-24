import Foundation
import CryptoKit
import CloudDriveContracts
import CloudDriveSupport
import GoogleAPIClientForRESTCore
import GoogleAPIClientForREST_Drive

/// Google Drive v3 path adapter for qualification, NOT an enabled production backend.
/// Drive permits duplicate names; drive.file can hide ungranted siblings. Accordingly
/// no conditional namespace mutation, versioned read, or full-tree proof is advertised.
public final class GoogleDriveStorageClient: StorageClient {
    public let rootPath: String
    public let rootID: String
    private let accessToken: @Sendable () async throws -> String
    private let session: URLSession
    private let downloadCoordinator: WebDAVDownloadCoordinator
    private let downloadSession: URLSession
    private static let folderMIME = "application/vnd.google-apps.folder"
    private static let fields = "kind,id,name,mimeType,size,createdTime,modifiedTime,parents,trashed,sha256Checksum,appProperties"
    private static let creationMarker = "clouddriveCreateIntent"
    // Volatile, same-instance qualification ownership only. Never persist or
    // admit arbitrary similarly named preexisting files after a restart.
    private struct FixtureOwnership { let rootID: String; let marker: String }
    private let fixtureLock = NSLock()
    private var fixtureOwnership: [String: FixtureOwnership] = [:]

    public var capabilities: StorageCapabilities {
        StorageCapabilities(supportsServerSideMove: false, supportsServerSideCopy: false)
    }
    public var requiresETagForUpdate: Bool { true }
    public var requiresVersionedFileDelete: Bool { true }
    public var requiresVerifiedDirectoryDeleteAdmission: Bool { true }
    public var supportsProductionVaultTrash: Bool { false }

    /// rootID is an optionally user-authorized folder ID (e.g. Google Picker), not a URL.
    /// rootPath is resolved below that ID and defaults to the entire app-visible root.
    public init(accessToken: @escaping @Sendable () async throws -> String, rootPath: String = "/", rootID: String = "root", session: URLSession = .shared) {
        self.accessToken = accessToken
        self.rootPath = rootPath
        self.rootID = rootID
        self.session = session
        let coordinator = WebDAVDownloadCoordinator(allowsRedirects: false)
        downloadCoordinator = coordinator
        downloadSession = URLSession(configuration: session.configuration, delegate: coordinator, delegateQueue: nil)
    }
    deinit { downloadSession.invalidateAndCancel() }

    private struct Item {
        let id: String
        let name: String
        let mimeType: String
        let size: String?
        let createdTime: Date?
        let modifiedTime: Date?
        let parents: [String]?
        let trashed: Bool?
        let sha256Checksum: String?
        let creationMarker: String?
        init(_ file: GTLRDrive_File) throws {
            guard let id = file.identifier, let name = file.name, let mime = file.mimeType else {
                throw StorageError.networkError("Malformed Google Drive metadata")
            }
            self.id = id; self.name = name; self.mimeType = mime
            size = file.size?.stringValue
            createdTime = file.createdTime?.date
            modifiedTime = file.modifiedTime?.date
            parents = file.parents
            trashed = file.trashed?.boolValue
            sha256Checksum = file.sha256Checksum?.lowercased()
            creationMarker = file.appProperties?.additionalProperty(forName:GoogleDriveStorageClient.creationMarker) as? String
        }
        var isFolder: Bool { mimeType == GoogleDriveStorageClient.folderMIME }
        var isBlob: Bool { !mimeType.hasPrefix("application/vnd.google-apps.") && size.flatMap(Int64.init).map { $0 >= 0 } == true }
    }
    /// Per-operation prepared ID and ownership marker. This protects a single
    /// invocation against ambiguous receipts; the production replay WAL must
    /// durably record the plan *before* dispatch to survive app/process death.
    private struct PreparedCreation {
        var id: String
        var parent: String
        var name: String
        var marker: String
        var length: Int64?
        var sha256: String?
        var isFolder: Bool { length == nil }
    }
    /// GTLR cancellation intentionally suppresses its callback, so a Swift
    /// continuation must be completed once by our wrapper, including races.
    private final class PendingQuery: @unchecked Sendable {
        private let lock = NSLock()
        private var ticket: GTLRServiceTicket?
        private var continuation: CheckedContinuation<Any?, Error>?
        private var cancelled = false
        private var finished = false
        private let mutating: Bool
        init(mutating: Bool) { self.mutating = mutating }
        private var cancellationError: Error {
            mutating ? StorageError.indeterminateMutation("Google Drive operation cancelled after submission") : CancellationError()
        }
        func register(_ continuation: CheckedContinuation<Any?, Error>) -> Bool {
            let shouldStart = lock.withLock {
                guard !cancelled, !finished else { return false }
                self.continuation = continuation
                return true
            }
            if !shouldStart { continuation.resume(throwing: CancellationError()) }
            return shouldStart
        }
        func bind(_ ticket: GTLRServiceTicket) {
            let cancel = lock.withLock { if !finished { self.ticket = ticket }; return cancelled }
            if cancel { ticket.cancel() }
        }
        func finish(_ result: Result<Any?, Error>) {
            let continuation = lock.withLock { () -> CheckedContinuation<Any?, Error>? in
                guard !finished else { return nil }; finished = true
                let value = self.continuation; self.continuation = nil; ticket = nil; return value
            }
            continuation?.resume(with: result)
        }
        func cancel() {
            let state = lock.withLock { () -> (GTLRServiceTicket?, CheckedContinuation<Any?, Error>?) in
                cancelled = true
                guard !finished, let continuation else { return (nil,nil) }
                finished = true; self.continuation = nil
                let ticket = self.ticket; self.ticket = nil
                return (ticket,continuation)
            }
            state.0?.cancel(); state.1?.resume(throwing:cancellationError)
        }
    }

    private static func idValid(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= 1024 && id.utf8.allSatisfy { (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95 }
    }
    private static func pathParts(_ path: String) throws -> [String] {
        let parts = path.split(separator: "/").map(String.init)
        guard !parts.contains(where: { $0 == "." || $0 == ".." || $0.utf8.contains(0) }) else { throw StorageError.invalidOperation }
        return parts
    }
    private static func literal(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'") + "'"
    }
    private static func path(_ parts: [String]) -> String { "/" + parts.joined(separator: "/") }
    private static func allowedOrigin(_ url: URL?) -> Bool {
        guard let url else { return false }
        return url.scheme == "https" && url.host == "www.googleapis.com" && (url.port == nil || url.port == 443) && url.user == nil && url.password == nil
    }
    /// GTLR/GTMSessionFetcher builds credentials, query URLs and resumable
    /// upload requests. Restrict both its first request and every SDK-created
    /// upload chunk to Google's HTTPS API origin, never forward redirected auth.
    private func authorizedService() async throws -> GTLRDriveService {
        let token = try await accessToken()
        guard !token.isEmpty, !token.contains("\r"), !token.contains("\n") else { throw StorageError.authenticationFailed }
        let service = GTLRDriveService()
        service.additionalHTTPHeaders = ["Authorization":"Bearer " + token]
        service.shouldFetchNextPages = false // inspect every page and its incompleteSearch flag ourselves
        service.isRetryEnabled = false // mutation retries must be owned by the qualified replay layer
        let configuredProtocols = session.configuration.protocolClasses ?? []
        service.fetcherService.reuseSession = false
        service.fetcherService.configurationBlock = { fetcher, configuration in
            configuration.protocolClasses = [GoogleDriveSDKOriginBoundary.self] + configuredProtocols
            configuration.httpCookieStorage = nil
            configuration.httpShouldSetCookies = false
            configuration.urlCache = nil
            configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
            fetcher.willRedirectBlock = { _, _, callback in callback(nil) }
        }
        return service
    }
    private func execute(_ query: GTLRQuery, mutating: Bool = false) async throws -> Any? {
        try Task.checkCancellation()
        let service = try await authorizedService()
        let pending = PendingQuery(mutating:mutating)
        return try await withTaskCancellationHandler(operation: {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                guard pending.register(continuation) else { return }
                let ticket = service.executeQuery(query, completionHandler: { ticket, object, error in
                    if let error {
                        let response = ticket.objectFetcher?.response
                        let status = ticket.statusCode
                        let reason = (GTLRErrorObject.underlyingObject(forError:error as NSError)?.errors ?? []).compactMap(\.reason)
                        if mutating && (status < 400 || [408,500,502,503,504].contains(status)) {
                            pending.finish(.failure(StorageError.indeterminateMutation("Google Drive SDK mutation receipt uncertain")))
                        } else if let response, let retry = StorageRetryAdvice.throttledResponse(response) {
                            pending.finish(.failure(retry))
                        } else {
                            let mapped: StorageError
                            switch status {
                            case 401: mapped = .authenticationFailed
                            case 403 where reason.contains("rateLimitExceeded") || reason.contains("userRateLimitExceeded"):
                                mapped = .serverError(statusCode:429,message:"Google Drive rate limited")
                            case 403 where reason.contains("accessNotConfigured") || reason.contains("serviceDisabled"):
                                mapped = .serverError(statusCode:403,message:"Google Drive API not enabled")
                            case 403: mapped = .permissionDenied
                            case 404: mapped = .notFound
                            case 400:
                                // Only explicitly allowed protocol categories;
                                // never reveal arbitrary SDK messages or JSON.
                                let known = ["badRequest","invalidArgument","invalidParameter","required","fieldNotWritable","fileNotModifiable"]
                                let category = known.first { reason.contains($0) } ?? "unspecified"
                                mapped = .serverError(statusCode:400,message:"Google Drive invalid request (\(category))")
                            case 400...599: mapped = .serverError(statusCode:status,message:"Google Drive SDK request rejected")
                            default: mapped = .networkError("Google Drive SDK transport or metadata failure")
                            }
                            // Never surface SDK NSError descriptions (URLs may contain upload session data).
                            _ = error
                            pending.finish(.failure(mapped))
                        }
                    } else {
                        pending.finish(.success(object))
                    }
                })
                pending.bind(ticket)
            }
        }, onCancel: { pending.cancel() })
    }
    private func executeItem(_ query: GTLRQuery, mutating: Bool = false) async throws -> Item {
        let result = try await execute(query,mutating:mutating)
        guard let file = result as? GTLRDrive_File, let item = try? Item(file) else {
            if mutating { throw StorageError.indeterminateMutation("Google Drive SDK mutation response unverified") }
            throw StorageError.networkError("Malformed Google Drive SDK metadata")
        }
        return item
    }
    private func check(_ response: URLResponse, accepted: Set<Int>) throws -> HTTPURLResponse {
        guard let http = response as? HTTPURLResponse else { throw StorageError.networkError("Invalid Google Drive response") }
        if accepted.contains(http.statusCode) { return http }
        if let retry = StorageRetryAdvice.throttledResponse(http) { throw retry }
        switch http.statusCode {
        case 401: throw StorageError.authenticationFailed
        case 403: throw StorageError.permissionDenied
        case 404: throw StorageError.notFound
        default: throw StorageError.serverError(statusCode: http.statusCode, message: "Google Drive request rejected")
        }
    }
    private func list(parent: String, name: String? = nil) async throws -> [Item] {
        guard Self.idValid(parent) else { throw StorageError.invalidOperation }
        var q = "\(Self.literal(parent)) in parents and trashed = false"
        if let name { q += " and name = \(Self.literal(name))" }
        var token: String?; var seen = Set<String>(); var all: [Item] = []; var ids = Set<String>()
        repeat {
            try Task.checkCancellation()
            let query = GTLRDriveQuery_FilesList.query()
            query.q = q; query.spaces = "drive"; query.corpora = "user"; query.pageSize = 1000
            query.fields = "kind,nextPageToken,incompleteSearch,files(\(Self.fields))"
            query.pageToken = token
            guard let page = try await execute(query) as? GTLRDrive_FileList else { throw StorageError.networkError("Malformed Google Drive SDK listing") }
            guard page.incompleteSearch?.boolValue != true else { throw StorageError.networkError("Incomplete Google Drive search") }
            for file in page.files ?? [] {
                let item = try Item(file)
                guard Self.idValid(item.id), item.trashed != true, ids.insert(item.id).inserted,
                      name == nil || item.name == name,
                      parent == "root" || item.parents == [parent] else { throw StorageError.networkError("Inconsistent Google Drive listing") }
                all.append(item)
            }
            token = page.nextPageToken
            if let token { guard !token.isEmpty, seen.insert(token).inserted else { throw StorageError.networkError("Repeated Google Drive page token") } }
        } while token != nil
        return all
    }
    private func unique(parent: String, name: String) async throws -> Item? {
        let matches = try await list(parent: parent, name: name)
        guard matches.count <= 1 else { throw StorageError.serverError(statusCode:409, message:"Ambiguous duplicate Google Drive names") }
        return matches.first
    }
    private func folderID(_ parts: [String], create: Bool = false, start: String? = nil) async throws -> String {
        var parent = start ?? rootID
        guard Self.idValid(parent) else { throw StorageError.invalidOperation }
        for part in parts {
            if let child = try await unique(parent: parent, name: part) {
                guard child.isFolder else { throw StorageError.invalidOperation }
                parent = child.id
            } else if create {
                parent = try await createFolder(name: part, parent: parent).id
            } else { throw StorageError.notFound }
        }
        return parent
    }
    /// Re-read a configured root by immutable ID on each entry point. A
    /// restricted drive.file token can lose access and files.list may then
    /// look empty; a known root returning 404 is never proof of absence.
    private func base() async throws -> String {
        guard Self.idValid(rootID) else { throw StorageError.invalidOperation }
        if rootID != "root" {
            let folder: Item
            do { folder = try await getByID(rootID) }
            catch StorageError.notFound { throw StorageError.permissionDenied }
            guard folder.id == rootID, folder.isFolder, folder.trashed == false else { throw StorageError.permissionDenied }
        }
        return try await folderID(Self.pathParts(rootPath))
    }
    private func getByID(_ id: String) async throws -> Item {
        guard Self.idValid(id) else { throw StorageError.invalidOperation }
        let query = GTLRDriveQuery_FilesGet.query(withFileId:id)
        query.fields = Self.fields
        return try await executeItem(query)
    }
    /// Opaque Drive user ID (not display email). Reauthorization must bind the
    /// same account ID before a saved mount/credential record can be reused.
    public func accountIdentity() async throws -> String {
        let query = GTLRDriveQuery_AboutGet.query(); query.fields = "kind,user(permissionId)"
        guard let about = try await execute(query) as? GTLRDrive_About, let id = about.user?.permissionId,
              !id.isEmpty, id.utf8.count <= 1024 else { throw StorageError.authenticationFailed }
        return id
    }
    private func target(_ path: String) async throws -> (parent: String, name: String) {
        let parts = try Self.pathParts(path)
        guard let name = parts.last else { throw StorageError.invalidOperation }
        let root = try await base()
        return (try await folderID(Array(parts.dropLast()), start: root), name)
    }
    private func find(_ path: String) async throws -> Item? {
        do { let t = try await target(path); return try await unique(parent:t.parent, name:t.name) }
        catch StorageError.notFound { return nil }
    }
    private func resource(_ item: Item, path: String) throws -> StorageResource {
        guard item.isFolder || item.isBlob else { throw StorageError.notSupported("Google Workspace documents and shortcuts are not raw files") }
        return StorageResource(path:path, displayName:item.name, isDirectory:item.isFolder, contentLength:item.size.flatMap(Int64.init) ?? 0, contentType:item.mimeType, creationDate:item.createdTime, lastModified:item.modifiedTime, etag:nil)
    }
    public func listDirectory(path: String) async throws -> [StorageResource] {
        let parts = try Self.pathParts(path), root = try await base()
        let parent = try await folderID(parts, start:root)
        let children = try await list(parent:parent)
        var names = Set<String>()
        return try children.map { item in
            guard !item.name.isEmpty, !item.name.contains("/"), item.name != ".", item.name != "..", !item.name.utf8.contains(0), names.insert(item.name).inserted else {
                throw StorageError.serverError(statusCode:409, message:"Ambiguous Google Drive namespace")
            }
            return try resource(item, path:Self.path(parts + [item.name]))
        }
    }
    public func listDirectoryPhysicalMetadata(path: String) async throws -> [StorageResource] {
        throw StorageError.notSupported("Google Drive per-file authorization cannot prove a complete physical listing")
    }
    public func currentResource(path: String) async throws -> StorageResource? {
        let parts = try Self.pathParts(path)
        if parts.isEmpty { _ = try await base(); return StorageResource(path:"/",displayName:"/",isDirectory:true,contentLength:0) }
        guard let item = try await find(path) else { return nil }
        return try resource(item, path:Self.path(parts))
    }
    public func exists(path: String) async throws -> Bool { try await currentResource(path:path) != nil }
    public func testConnection() async throws -> Bool {
        _ = try await list(parent:base())
        return true
    }
    public func remoteFileProbe(path: String) async throws -> (size:Int64,etag:String?)? {
        guard let item = try await find(path), item.isBlob, let size = item.size.flatMap(Int64.init) else { return nil }
        return (size,nil)
    }

    private func verifyTarget(_ item: Item, parent: String, name: String) async throws {
        do {
            guard let found = try await unique(parent:parent, name:name), found.id == item.id else {
                throw StorageError.indeterminateMutation("Google Drive destination identity uncertain")
            }
        } catch { throw StorageError.indeterminateMutation("Google Drive destination identity uncertain") }
    }
    private func prepareCreation(name: String, parent: String, length: Int64? = nil, sha256: String? = nil) async throws -> PreparedCreation {
        guard Self.idValid(parent), !name.isEmpty, !name.contains("/"), name != ".", name != "..", !name.utf8.contains(0),
              (length == nil) == (sha256 == nil) else { throw StorageError.invalidOperation }
        let query = GTLRDriveQuery_FilesGenerateIds.query(); query.count = 1; query.space = "drive"; query.type = "files"
        query.fields = "kind,ids,space"
        guard let result = try await execute(query) as? GTLRDrive_GeneratedIds, result.space == "drive",
              let ids = result.ids, ids.count == 1, let id = ids.first, Self.idValid(id), id != "root" else {
            throw StorageError.networkError("Google Drive failed to reserve one creation ID")
        }
        return PreparedCreation(id:id,parent:parent,name:name,marker:UUID().uuidString,length:length,sha256:sha256)
    }
    private func metadataForCreation(_ plan: PreparedCreation, includeMimeType: Bool = true) -> GTLRDrive_File {
        let metadata = GTLRDrive_File(); metadata.identifier = plan.id; metadata.name = plan.name
        if includeMimeType { metadata.mimeType = plan.isFolder ? Self.folderMIME : "application/octet-stream" }
        metadata.parents = [plan.parent]
        let properties = GTLRDrive_File_AppProperties()
        properties.setAdditionalProperty(plan.marker,forName:Self.creationMarker)
        metadata.appProperties = properties
        return metadata
    }
    private func exactCreation(_ plan: PreparedCreation) async throws -> Item {
        do {
            let item = try await getByID(plan.id)
            guard item.id == plan.id, item.name == plan.name, item.trashed == false,
                  item.creationMarker == plan.marker, item.isFolder == plan.isFolder,
                  let parents = item.parents, parents.count == 1, parents.allSatisfy(Self.idValid),
                  plan.parent == "root" || parents == [plan.parent] else { throw StorageError.invalidOperation }
            if !plan.isFolder {
                guard item.isBlob, item.size.flatMap(Int64.init) == plan.length,
                      item.sha256Checksum == plan.sha256 else { throw StorageError.invalidOperation }
            }
            // Drive's root alias may not equal actual parent ID; a matching
            // root-filtered list plus the direct-ID parent proof binds both.
            guard let visible = try await unique(parent:plan.parent,name:plan.name), visible.id == item.id,
                  visible.parents == parents, visible.creationMarker == plan.marker,
                  visible.trashed == false, visible.mimeType == item.mimeType, visible.size == item.size,
                  visible.sha256Checksum == item.sha256Checksum else { throw StorageError.invalidOperation }
            return item
        } catch { throw StorageError.indeterminateMutation("Google Drive prepared creation identity or contents unverified") }
    }
    private func executePreparedCreation(_ query: GTLRQuery, plan: PreparedCreation, copySourceMIME: String? = nil) async throws -> Item {
        let receipt: Item?
        do { receipt = try await executeItem(query,mutating:true) }
        catch {
            // 409 confirms ID collision, not successful completion. A timeout
            // may already have committed. Reconcile by exact generated ID,
            // never allocate a new ID or retry by display name.
            guard !Task.isCancelled else { throw error }
            let storage = error as? StorageError
            switch storage {
            case .indeterminateMutation?, .serverError(statusCode:409,message:_)?: break
            default: throw error
            }
            receipt = nil
        }
        // A contradictory successful native COPY receipt is not equivalent
        // to a lost response: it may describe an unexpected extra object.
        if let mime = copySourceMIME, let receipt {
            guard receipt.id == plan.id, receipt.name == plan.name, receipt.mimeType == mime,
                  receipt.isBlob, receipt.trashed == false, receipt.size.flatMap(Int64.init) == plan.length,
                  receipt.sha256Checksum == plan.sha256, receipt.creationMarker == plan.marker,
                  let parents = receipt.parents, parents.count == 1,
                  plan.parent == "root" || parents == [plan.parent] else {
                throw StorageError.indeterminateMutation("Google Drive COPY receipt identity or bytes unverified")
            }
        }
        let proven = try await exactCreation(plan)
        if let mime = copySourceMIME, proven.mimeType != mime { throw StorageError.indeterminateMutation("Google Drive COPY changed source MIME type") }
        fixtureLock.withLock {
            if plan.parent == "root", plan.isFolder, Self.isQualificationRootName(plan.name) {
                fixtureOwnership[proven.id] = FixtureOwnership(rootID:proven.id,marker:plan.marker)
            } else if let owner = fixtureOwnership[plan.parent] {
                fixtureOwnership[proven.id] = FixtureOwnership(rootID:owner.rootID,marker:plan.marker)
            }
        }
        return proven
    }
    private func createFolder(name: String, parent: String) async throws -> Item {
        let plan = try await prepareCreation(name:name,parent:parent)
        let query = GTLRDriveQuery_FilesCreate.query(withObject:metadataForCreation(plan),uploadParameters:nil)
        query.fields = Self.fields
        return try await executePreparedCreation(query,plan:plan)
    }
    /// Create one isolated application-managed folder under My Drive. Caller
    /// must keep the returned ID (not its alias). Name uniqueness is checked
    /// only in the app-visible scope, not an atomic server primitive.
    public func createAppManagedRoot(name: String) async throws -> String {
        guard rootID == "root", try Self.pathParts(rootPath).isEmpty else { throw StorageError.invalidOperation }
        guard try await unique(parent:"root",name:name) == nil else { throw StorageError.serverError(statusCode:409,message:"Google Drive visible name already exists") }
        return try await createFolder(name:name,parent:"root").id
    }
    private static func isQualificationRootName(_ name: String) -> Bool {
        let prefix = "CD-OAuth-QA-"
        guard name.hasPrefix(prefix), let id = UUID(uuidString:String(name.dropFirst(prefix.count))),
              id.uuidString != "00000000-0000-0000-0000-000000000000" else { return false }
        return name == prefix + id.uuidString.lowercased()
    }
    private func verifiedFixtureItem(parent: String, name: String, root: String?, directory: Bool) async throws -> Item {
        guard let visible = try await unique(parent:parent,name:name),
              let owner = fixtureLock.withLock({ fixtureOwnership[visible.id] }),
              owner.rootID == (root ?? visible.id), visible.creationMarker == owner.marker,
              visible.isFolder == directory, visible.trashed == false else { throw StorageError.permissionDenied }
        let direct = try await getByID(visible.id)
        guard direct.id == visible.id, direct.name == name, direct.isFolder == directory,
              direct.trashed == false, direct.creationMarker == owner.marker,
              direct.parents == visible.parents, let parents = direct.parents, parents.count == 1,
              parent == "root" || parents == [parent] else { throw StorageError.permissionDenied }
        return direct
    }
    /// Recoverable single-file Trash probe ONLY, not StorageClient.delete or
    /// conditional mutation support. The exact synthetic hierarchy must have
    /// been created+verified by this same driver instance. We deliberately do
    /// not provide a recursive or permanent deletion helper for Google Drive.
    func trashQualificationFixtureFile(rootName: String, relativePath: String, expectedContents: Data) async throws {
        guard rootID == "root", try Self.pathParts(rootPath).isEmpty,
              Self.isQualificationRootName(rootName), expectedContents.count <= 1024 * 1024 else { throw StorageError.permissionDenied }
        let parts = try Self.pathParts(relativePath)
        guard !parts.isEmpty, parts.count <= 8, parts.joined(separator:"/") == relativePath,
              let name = parts.last else { throw StorageError.invalidOperation }
        let root = try await verifiedFixtureItem(parent:"root",name:rootName,root:nil,directory:true)
        var parent = root.id
        for component in parts.dropLast() {
            let folder = try await verifiedFixtureItem(parent:parent,name:component,root:root.id,directory:true)
            parent = folder.id
        }
        let item = try await verifiedFixtureItem(parent:parent,name:name,root:root.id,directory:false)
        let expectedSHA = Self.hex(SHA256.hash(data:expectedContents))
        guard item.isBlob, item.size.flatMap(Int64.init) == Int64(expectedContents.count), item.sha256Checksum == expectedSHA else {
            throw StorageError.permissionDenied
        }
        try Task.checkCancellation()
        let metadata=GTLRDrive_File(); metadata.trashed=NSNumber(value:true)
        let query=GTLRDriveQuery_FilesUpdate.query(withObject:metadata,fileId:item.id,uploadParameters:nil)
        query.fields=Self.fields
        do { _ = try await executeItem(query,mutating:true) }
        catch {
            guard !Task.isCancelled, case StorageError.indeterminateMutation = error else { throw error }
            // If response was lost, prove the exact ID is in Google Trash.
            // Never retry or take a permanent-delete fallback.
        }
        do {
            let confirmed = try await getByID(item.id)
            guard confirmed.id == item.id, confirmed.name == name, confirmed.isBlob, confirmed.trashed == true,
                  confirmed.creationMarker == item.creationMarker, confirmed.parents == item.parents,
                  confirmed.size.flatMap(Int64.init) == Int64(expectedContents.count), confirmed.sha256Checksum == expectedSHA,
                  try await unique(parent:parent,name:name) == nil else { throw StorageError.invalidOperation }
        } catch { throw StorageError.indeterminateMutation("Google Drive qualification recovery Trash placement unverified") }
        fixtureLock.withLock { _ = fixtureOwnership.removeValue(forKey:item.id) }
    }
    /// Drive folders cannot be safely removed even when their visible listing
    /// is empty; the API recursively deletes owned but potentially invisible
    /// descendants. No test-only exception is made.
    public func removeEmptyDirectory(path: String, stagingPath: String) async throws {
        throw StorageError.notSupported("Google Drive cannot prove nonrecursive empty-directory removal")
    }
    /// Experimental raw create; this is NOT an exclusive or transactional mkdir.
    public func createDirectory(path: String) async throws {
        let root = try await base()
        _ = try await folderID(Self.pathParts(path), create:true, start:root)
    }
    public func delete(path: String) async throws { try await delete(path:path, expectedETag:nil) }
    public func delete(path: String, expectedETag: String?) async throws {
        guard expectedETag == nil else { throw StorageError.notSupported("Google Drive conditional delete is unqualified") }
        let t = try await target(path)
        guard let item = try await unique(parent:t.parent,name:t.name) else { throw StorageError.notFound }
        guard item.isBlob else { throw StorageError.notSupported("Google Drive cannot prove all folder descendants were authorized") }
        let query = GTLRDriveQuery_FilesDelete.query(withFileId:item.id)
        _ = try await execute(query,mutating:true)
        do { guard try await unique(parent:t.parent,name:t.name) == nil else { throw StorageError.invalidOperation } }
        catch { throw StorageError.indeterminateMutation("Google Drive deletion not independently observed") }
    }
    public func move(from sourcePath: String, to destinationPath: String) async throws {
        try await move(from:sourcePath,to:destinationPath,expectedETag:nil)
    }
    public func move(from sourcePath: String, to destinationPath: String, expectedETag: String?) async throws {
        guard expectedETag == nil else { throw StorageError.notSupported("Google Drive conditional move is unqualified") }
        let src = try await target(sourcePath), dst = try await target(destinationPath)
        guard let item = try await unique(parent:src.parent, name:src.name), item.isFolder || item.isBlob else { throw StorageError.notFound }
        if src.parent == dst.parent && src.name == dst.name { return }
        guard try await unique(parent:dst.parent,name:dst.name) == nil else { throw StorageError.serverError(statusCode:412,message:"Destination already visible") }
        let metadata = GTLRDrive_File(); metadata.name = dst.name
        let query = GTLRDriveQuery_FilesUpdate.query(withObject:metadata,fileId:item.id,uploadParameters:nil)
        query.fields = Self.fields
        if src.parent != dst.parent {
            // The root alias is not necessarily the real parent ID. Use returned IDs.
            guard let parents = item.parents, parents.count == 1, let oldID = parents.first, Self.idValid(oldID) else { throw StorageError.invalidOperation }
            query.addParents = dst.parent; query.removeParents = oldID
        }
        let moved = try await executeItem(query,mutating:true)
        guard moved.id == item.id, moved.name == dst.name else { throw StorageError.indeterminateMutation("Google Drive move response unverified") }
        try await verifyTarget(moved,parent:dst.parent,name:dst.name)
        do { guard try await unique(parent:src.parent,name:src.name) == nil else { throw StorageError.invalidOperation } }
        catch { throw StorageError.indeterminateMutation("Google Drive move source state uncertain") }
    }
    public func moveWithRevision(from sourcePath: String, to destinationPath: String, expectedETag: String?) async throws -> String? {
        try await move(from:sourcePath,to:destinationPath,expectedETag:expectedETag); return nil
    }
    /// Raw qualified-test file copy only. Drive's destination names are not
    /// exclusive, and the source read is not version-pinned. The exact generated
    /// copy ID and captured source SHA-256 must be observed after the request.
    public func copy(from sourcePath: String, to destinationPath: String) async throws {
        let src = try await target(sourcePath), dst = try await target(destinationPath)
        guard let visible = try await unique(parent:src.parent,name:src.name) else { throw StorageError.notFound }
        guard visible.isBlob, !visible.isFolder else { throw StorageError.notSupported("Google Drive folder/shortcut copy cannot prove complete source visibility") }
        // A known-ID 404 may mean scope loss rather than missing source.
        let source: Item
        do { source = try await getByID(visible.id) }
        catch StorageError.notFound { throw StorageError.permissionDenied }
        guard source.id == visible.id, source.name == src.name, source.parents == visible.parents,
              source.mimeType == visible.mimeType, source.isBlob, source.trashed == false,
              let size = source.size.flatMap(Int64.init), size >= 0, source.size == visible.size,
              let digest = source.sha256Checksum, digest.count == 64,
              digest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              digest == visible.sha256Checksum else { throw StorageError.notSupported("Google Drive COPY source SHA-256 or identity unavailable") }
        guard try await unique(parent:dst.parent,name:dst.name) == nil else { throw StorageError.serverError(statusCode:409,message:"Google Drive COPY visible destination exists") }
        let plan=try await prepareCreation(name:dst.name,parent:dst.parent,length:size,sha256:digest)
        guard plan.id != source.id else { throw StorageError.invalidOperation }
        let query=GTLRDriveQuery_FilesCopy.query(withObject:metadataForCreation(plan,includeMimeType:false),fileId:source.id)
        query.fields=Self.fields
        _ = try await executePreparedCreation(query,plan:plan,copySourceMIME:source.mimeType)
    }
    public func copy(from sourcePath: String, to destinationPath: String, expectedETag: String?) async throws -> String? {
        throw StorageError.notSupported("Google Drive conditional copy is unqualified")
    }
    public func copyVerifiedSource(from sourcePath: String, to destinationPath: String, sourceETag: String?) async throws -> String? {
        throw StorageError.notSupported("Google Drive conditional copy is unqualified")
    }

    public func downloadFile(path: String, to destinationURL: URL, progress: @escaping (Double) -> Void) async throws {
        _ = try await downloadFile(path:path,to:destinationURL,expectedETag:nil,progress:progress)
    }
    public func downloadFile(path: String, to destinationURL: URL, expectedETag: String?, progress: @escaping (Double) -> Void) async throws -> String? {
        try await downloadRaw(path:path,to:destinationURL,expectedETag:expectedETag,maximumBytes:nil,progress:progress)
    }
    public func downloadFile(path: String, to destinationURL: URL, expectedETag: String?, maximumBytes: Int64, progress: @escaping (Double) -> Void) async throws -> String? {
        try await downloadRaw(path:path,to:destinationURL,expectedETag:expectedETag,maximumBytes:maximumBytes,progress:progress)
    }
    private func downloadRaw(path: String, to destinationURL: URL, expectedETag: String?, maximumBytes: Int64?, progress: @escaping (Double) -> Void) async throws -> String? {
        try await AsyncConcurrencyLimiter.storageDownloads.withPermit {
            try await self.downloadRawUnbounded(path: path, to: destinationURL, expectedETag: expectedETag, maximumBytes: maximumBytes, progress: progress)
        }
    }

    private func downloadRawUnbounded(path: String, to destinationURL: URL, expectedETag: String?, maximumBytes: Int64?, progress: @escaping (Double) -> Void) async throws -> String? {
        guard expectedETag == nil else { throw StorageError.notSupported("Google Drive version-pinned download is unqualified") }
        guard let item = try await find(path), item.isBlob, let expectedSize = item.size.flatMap(Int64.init) else { throw StorageError.notFound }
        guard maximumBytes.map({ $0 >= expectedSize }) ?? true else { throw StorageError.invalidOperation }
        let query = GTLRDriveQuery_FilesGet.queryForMedia(withFileId:item.id)
        let service = try await authorizedService()
        // Use the official SDK-generated media request and the existing bounded
        // download coordinator so large blobs are streamed directly to disk.
        let sdkRequest = await service.request(for:query)
        var req = sdkRequest as URLRequest
        guard Self.allowedOrigin(req.url), req.httpMethod == "GET" else { throw StorageError.invalidOperation }
        req.setValue("identity",forHTTPHeaderField:"Accept-Encoding")
        let result: (URL, URLResponse)
        do { result = try await downloadCoordinator.download(session:downloadSession, request:req, maximumBytes:maximumBytes ?? expectedSize,progress:progress) }
        catch { if Task.isCancelled { throw CancellationError() }; throw StorageError.networkError("Google Drive download failed") }
        let temp = result.0; defer { try? FileManager.default.removeItem(at:temp) }
        let http = try check(result.1,accepted:[200])
        if let encoding = http.value(forHTTPHeaderField:"Content-Encoding"), encoding.lowercased() != "identity" { throw StorageError.invalidOperation }
        guard let size = try temp.resourceValues(forKeys:[.fileSizeKey]).fileSize, Int64(size) == expectedSize,
              http.value(forHTTPHeaderField:"Content-Length").map({ Int64($0) == expectedSize }) ?? true else { throw StorageError.invalidOperation }
        try Task.checkCancellation()
        let fm = FileManager.default, parent = destinationURL.deletingLastPathComponent()
        try fm.createDirectory(at:parent,withIntermediateDirectories:true)
        let stage = parent.appendingPathComponent(".clouddrive_staging_" + UUID().uuidString)
        defer { try? fm.removeItem(at:stage) }
        do { try fm.moveItem(at:temp,to:stage) } catch { try fm.copyItem(at:temp,to:stage) }
        try Task.checkCancellation()
        if fm.fileExists(atPath:destinationURL.path) { _ = try fm.replaceItemAt(destinationURL,withItemAt:stage) }
        else { try fm.moveItem(at:stage,to:destinationURL) }
        progress(1); return nil
    }
    public func downloadRange(path: String, range: ClosedRange<Int64>, expectedETag: String?) async throws -> Data {
        // Independent random access would mix versions; don't silently fall back to unpinned full downloads.
        throw StorageError.notSupported("Google Drive independently pinned range is unqualified")
    }
    public func uploadFile(localURL: URL, to remotePath: String, progress: @escaping (Double) -> Void) async throws {
        _ = try await uploadFile(localURL:localURL,to:remotePath,mode:.forceOverwrite,progress:progress)
    }
    public func uploadFile(localURL: URL, to remotePath: String, mode: StorageWriteMode, progress: @escaping (Double) -> Void) async throws -> String? {
        try await AsyncConcurrencyLimiter.storageUploads.withPermit {
            try await self.uploadUnbounded(localURL: localURL, to: remotePath, mode: mode, progress: progress)
        }
    }

    private func uploadUnbounded(localURL: URL, to remotePath: String, mode: StorageWriteMode, progress: @escaping (Double) -> Void) async throws -> String? {
        guard mode == .forceOverwrite else { throw StorageError.notSupported("Google Drive exclusive create and conditional replacement are unqualified") }
        let t = try await target(remotePath), existing = try await unique(parent:t.parent,name:t.name)
        guard existing?.isBlob ?? true else { throw StorageError.invalidOperation }
        // Do not trust URL.resourceValues' cached size on a URL reused after
        // a local atomic replacement or repeated overwrite.
        let attrs = try FileManager.default.attributesOfItem(atPath:localURL.path)
        guard attrs[.type] as? FileAttributeType == .typeRegular,
              let length = (attrs[.size] as? NSNumber)?.int64Value, length >= 0 else { throw StorageError.invalidOperation }
        // For a content-only overwrite, Google's documented simple media PATCH
        // avoids attaching a rename/metadata payload (and avoids the separate
        // SDK resumable-update handshake for small writes). Bound in-memory
        // bytes to the advertised Google small upload range, including 0.
        let smallOverwrite = existing != nil && length <= 4 * 1024 * 1024
        let payload: Data? = smallOverwrite ? try Self.readSmall(localURL, length:length) : nil
        let expectedSHA = try payload.map { Self.hex(SHA256.hash(data:$0)) } ?? Self.sha256(localURL)
        let plan: PreparedCreation?
        let metadata: GTLRDrive_File
        if existing == nil {
            let prepared = try await prepareCreation(name:t.name,parent:t.parent,length:length,sha256:expectedSHA)
            plan = prepared; metadata = metadataForCreation(prepared)
        } else {
            // Explicit forceOverwrite changes contents of this exact blob ID;
            // don't request a rename, parent change, or app-property replace.
            plan = nil; metadata = GTLRDrive_File()
        }
        let upload: GTLRUploadParameters
        if let payload {
            upload = GTLRUploadParameters(data:payload,mimeType:"application/octet-stream")
            upload.shouldUploadWithSingleRequest = true
            upload.shouldSendUploadOnly = true
        } else if length == 0 {
            // New empty file still requires creation metadata.
            upload = GTLRUploadParameters(data:Data(), mimeType:"application/octet-stream")
            upload.shouldUploadWithSingleRequest = true
        } else {
            upload = GTLRUploadParameters(fileURL:localURL, mimeType:"application/octet-stream")
        }
        upload.useBackgroundSession = false
        let query: GTLRDriveQuery
        if let existing { query = GTLRDriveQuery_FilesUpdate.query(withObject:metadata,fileId:existing.id,uploadParameters:upload) }
        else { query = GTLRDriveQuery_FilesCreate.query(withObject:metadata,uploadParameters:upload) }
        query.fields = Self.fields
        query.executionParameters.uploadProgressBlock = { _, sent, total in
            if total > 0 { progress(min(0.999,Double(sent) / Double(total))) }
        }
        let item: Item
        if let plan { item = try await executePreparedCreation(query,plan:plan) }
        else { item = try await executeItem(query,mutating:true) }
        guard Self.idValid(item.id), item.isBlob, item.name == t.name, item.size.flatMap(Int64.init) == length, existing.map({$0.id == item.id}) ?? true else {
            throw StorageError.indeterminateMutation("Google Drive upload response unverified")
        }
        if let existing {
            // The direct-ID read also prevents a successful-size-only response
            // from concealing a content mismatch or an unexpected relocation.
            do {
                let confirmed = try await getByID(existing.id)
                guard confirmed.id == existing.id, confirmed.name == t.name,
                      confirmed.parents == existing.parents, confirmed.trashed == false,
                      confirmed.isBlob, confirmed.size.flatMap(Int64.init) == length,
                      confirmed.sha256Checksum == expectedSHA,
                      let visible = try await unique(parent:t.parent,name:t.name), visible.id == confirmed.id,
                      visible.parents == confirmed.parents, visible.size == confirmed.size,
                      visible.sha256Checksum == confirmed.sha256Checksum else { throw StorageError.invalidOperation }
            } catch { throw StorageError.indeterminateMutation("Google Drive overwrite contents or identity unverified") }
        }
        progress(1); return nil
    }
    private static func readSmall(_ url: URL, length: Int64) throws -> Data {
        guard length >= 0, length <= 4 * 1024 * 1024 else { throw StorageError.invalidOperation }
        let handle = try FileHandle(forReadingFrom:url); defer { try? handle.close() }
        var result = Data()
        while result.count <= Int(length) {
            try Task.checkCancellation()
            let count = min(1024 * 1024, Int(length) + 1 - result.count)
            guard count > 0, let data = try handle.read(upToCount:count), !data.isEmpty else { break }
            result.append(data)
        }
        guard result.count == Int(length) else { throw StorageError.invalidOperation }
        return result
    }
    private static func hex(_ digest: SHA256.Digest) -> String { digest.map { String(format:"%02x",$0) }.joined() }
    private static func sha256(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom:url); defer { try? handle.close() }
        var hash = SHA256()
        while let data = try handle.read(upToCount:1024 * 1024), !data.isEmpty {
            try Task.checkCancellation(); hash.update(data:data)
        }
        return hex(hash.finalize())
    }
}

/// Blocks unexpected SDK-generated upload session URLs before any request is sent.
/// The protocol returns false for the only approved Google API origin.
private final class GoogleDriveSDKOriginBoundary: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool {
        guard let url = request.url else { return true }
        return !(url.scheme == "https" && url.host == "www.googleapis.com" && (url.port == nil || url.port == 443) && url.user == nil && url.password == nil)
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { client?.urlProtocol(self,didFailWithError:StorageError.permissionDenied) }
    override func stopLoading() {}
}
