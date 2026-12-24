import Foundation
@testable import CloudDriveStorage
import CloudDriveContracts
@testable import CloudDriveCore

private enum DAVUploadProofFailure: Error { case assertion(String) }
private final class DAVUploadCancellationBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<String?, Error>?
    private var requested = false
    func cancel() {
        let current = lock.withLock { requested = true; return task }
        current?.cancel()
    }
    func bind(_ task: Task<String?, Error>) {
        let shouldCancel = lock.withLock { self.task = task; return requested }
        if shouldCancel { task.cancel() }
    }
}
private final class DAVUploadProofProtocol: URLProtocol {
    static var handle: ((URLRequest) throws -> (Int, [String: String], Data))?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            let (status, headers, body) = try Self.handle!(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}
func runWebDAVUploadProofRegressionTests() async throws {
    func require(_ value: Bool, _ message: String) throws { if !value { throw DAVUploadProofFailure.assertion(message) } }
    let local = FileManager.default.temporaryDirectory.appendingPathComponent("dav-proof-" + UUID().uuidString)
    defer {
        try? FileManager.default.removeItem(at: local)
        DAVUploadProofProtocol.handle = nil
    }
    let bytes = Data("accepted bytes".utf8)
    try bytes.write(to: local)
    var commits = 0
    var remote: Data?
    var revision = "\"committed\""
    var includeETag = true
    var changeDuringRead = false
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [DAVUploadProofProtocol.self]
    let session = URLSession(configuration: config)
    defer { session.invalidateAndCancel() }
    let client = WebDAVClient(baseURL: URL(string: "https://fixture.invalid/dav")!, username: "fixture", password: "fixture", session: session)
    let missingSource = local.deletingLastPathComponent().appendingPathComponent("missing-" + UUID().uuidString)
    var missingSourceRejected = false
    do { _ = try await client.uploadFile(localURL: missingSource, to: "/a", mode: .createIfAbsent) { _ in } }
    catch WebDAVError.fileNotFound { missingSourceRejected = true }
    try require(missingSourceRejected,
        "Source validation before the request must remain an ordinary retryable failure, not proof-required")
    DAVUploadProofProtocol.handle = { request in
        switch request.httpMethod {
        case "PUT":
            if remote != nil { return (412, [:], Data()) }
            commits += 1
            remote = bytes
            throw URLError(.networkConnectionLost)
        case "PROPFIND":
            try require(request.value(forHTTPHeaderField: "Depth") == "0", "Upload proof must use exact-path Depth: 0 PROPFIND")
            guard remote != nil else { return (404, [:], Data()) }
            let etagProperty = includeETag ? "<D:getetag>\(revision)</D:getetag>" : ""
            let xml = "<D:multistatus xmlns:D=\"DAV:\"><D:response><D:href>/dav/a</D:href><D:propstat><D:prop>\(etagProperty)<D:getcontentlength>\(remote?.count ?? 0)</D:getcontentlength></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response></D:multistatus>"
            return (207, [:], Data(xml.utf8))
        case "GET":
            if changeDuringRead { revision = "\"newer\""; changeDuringRead = false }
            guard request.value(forHTTPHeaderField: "If-Match") == revision else { return (412, [:], Data()) }
            guard let remote else { return (404, [:], Data()) }
            if request.value(forHTTPHeaderField: "Range") != nil {
                return (206, ["ETag": revision, "Content-Range": "bytes 0-3/\(remote.count)"], remote.prefix(4))
            }
            return (200, ["ETag": revision], remote)
        default: throw DAVUploadProofFailure.assertion("Unexpected request")
        }
    }
    let proven = try await client.uploadFile(localURL: local, to: "/a", mode: .createIfAbsent) { _ in }
    try require(proven == revision && commits == 1, "Lost PUT response must be proved by complete same-revision bytes")
    let storage = WebDAVStorageClient(webDAVClient: client)
    let erasedStorage: StorageClient = storage
    let exactResource = try await erasedStorage.currentResource(path: "/a")
    try require(exactResource?.etag == revision, "Protocol-erased encrypted proof must dispatch to WebDAV's exact Depth: 0 resource lookup")
    let directProof = try await storage.verifyUploadedContent(localURL: local, remotePath: "/a")
    try require(directProof == revision, "StorageClient direct proof must compare every byte and return the actual strong ETag")
    let databaseRoot = local.deletingLastPathComponent().appendingPathComponent("dav-proof-vfs-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: databaseRoot) }
    let database = VFSDatabase(vaultId: "dav-upload-proof", directory: databaseRoot)
    let provider = DirectMappingVFSProvider(vaultId: "dav-upload-proof", storagePath: "/", storageClient: storage, database: database)
    let vfs = VirtualFileSystem(vaultId: "dav-upload-proof")
    vfs.activeProvider = provider
    let acceptedModifiedAt = Date(timeIntervalSince1970: 1_700_000_000)
    let directReplacement = try await vfs.verifyUploadForSync(localURL: local, name: "a", parentId: "ROOT", acceptedSize: Int64(bytes.count), acceptedModifiedAt: acceptedModifiedAt)
    try require(directReplacement?.id == "/a"
                && directReplacement?.remotePath == "/a"
                && directReplacement?.etag == revision
                && directReplacement?.size == Int64(bytes.count)
                && directReplacement?.modifiedAt == acceptedModifiedAt
                && directReplacement?.parentId == "ROOT"
                && directReplacement?.localPath == nil
                && directReplacement?.syncStatus == .synced,
                "Direct SyncVaultAccess proof must preserve the accepted replacement fields")
    var sameBytesConflict = false
    do { _ = try await client.uploadFile(localURL: local, to: "/a", mode: .createIfAbsent) { _ in } }
    catch let error as StorageError { sameBytesConflict = error.isPreconditionFailure }
    catch let attempt as StorageUploadAttemptError {
        sameBytesConflict = (attempt.underlying as? StorageError)?.isPreconditionFailure == true
    }
    try require(sameBytesConflict && commits == 1 && remote == bytes,
        "A definitive 412 must remain a conflict even when another writer stored identical bytes")
    try require(!StorageContentVerification.mayHaveCommitted(
        StorageError.serverError(statusCode: 412, message: "Precondition Failed")),
        "Automatic post-error proof must exclude precondition failures")
    let different = Data("different byte".utf8)
    try require(different.count == bytes.count, "Different-content fixture must have the same size")
    try different.write(to: local)
    let differentProof = try await storage.verifyUploadedContent(localURL: local, remotePath: "/a")
    try require(differentProof == nil, "Same-size different bytes must never produce direct content proof")
    var conflict = false
    do { _ = try await client.uploadFile(localURL: local, to: "/a", mode: .createIfAbsent) { _ in } }
    catch let error as StorageError { conflict = error.isPreconditionFailure }
    catch let attempt as StorageUploadAttemptError {
        conflict = (attempt.underlying as? StorageError)?.isPreconditionFailure == true
    }
    try require(conflict && remote == bytes, "Same-size different content must retain remote conflict")
    try bytes.write(to: local)
    revision = "W/\"committed\""
    let weakProof = try await storage.verifyUploadedContent(localURL: local, remotePath: "/a")
    try require(weakProof == nil, "Weak ETags cannot pin a byte-proof revision")
    includeETag = false
    let missingTagProof = try await storage.verifyUploadedContent(localURL: local, remotePath: "/a")
    try require(missingTagProof == nil, "Missing ETags cannot pin a byte-proof revision")
    includeETag = true
    revision = "\"committed\""
    changeDuringRead = true
    let changedProof = try await storage.verifyUploadedContent(localURL: local, remotePath: "/a")
    try require(changedProof == nil, "Direct verification must not cross remote revisions")
    let range = try await client.downloadRange(path: "/a", range: 0...3, expectedETag: revision)
    try require(range == bytes.prefix(4), "Range reads must send the selected revision")
    var staleRejected = false
    do { _ = try await client.downloadRange(path: "/a", range: 0...3, expectedETag: "\"old\"") }
    catch { staleRejected = true }
    try require(staleRejected, "Stale range reads must reject mixed-revision bytes")
    remote = nil
    let missingProof = try await storage.verifyUploadedContent(localURL: local, remotePath: "/a")
    try require(missingProof == nil, "A missing remote object has no upload proof")

    // Cancellation racing a received 412 must not hide the conflict or trigger
    // automatic content proof. The cancellation box covers either task/handler order.
    let conflictCancellation = DAVUploadCancellationBox()
    var cancelled412ProofRequests = 0
    DAVUploadProofProtocol.handle = { request in
        switch request.httpMethod {
        case "PUT":
            return (412, [:], Data())
        default:
            cancelled412ProofRequests += 1
            throw DAVUploadProofFailure.assertion("A definitive cancelled 412 must not invoke proof")
        }
    }
    client.uploadCoordinator.setResponseObserverForTesting { response in
        if response.statusCode == 412 { conflictCancellation.cancel() }
    }
    defer { client.uploadCoordinator.setResponseObserverForTesting(nil) }
    let cancelledConflict = Task { try await client.uploadFile(localURL: local, to: "/a", mode: .createIfAbsent) { _ in } }
    conflictCancellation.bind(cancelledConflict)
    var cancelledConflictPreserved = false
    var cancelledConflictError = "nil"
    do { _ = try await cancelledConflict.value }
    catch let error as StorageError {
        cancelledConflictError = "storage:\(error)"
        cancelledConflictPreserved = error.isPreconditionFailure
    }
    catch let attempt as StorageUploadAttemptError {
        cancelledConflictError = "attempt:\(attempt.underlying)"
        cancelledConflictPreserved = (attempt.underlying as? StorageError)?.isPreconditionFailure == true
    }
    catch { cancelledConflictError = "other:\(error)" }
    client.uploadCoordinator.setResponseObserverForTesting(nil)
    try require(cancelledConflictPreserved && cancelled412ProofRequests == 0,
        "Cancellation must preserve an already received definitive 412 (error=\(cancelledConflictError))")

    // With no definitive response, cancellation after the request began remains
    // ambiguous and carries the explicit attempt boundary to the sync worker.
    let successCancellation = DAVUploadCancellationBox()
    DAVUploadProofProtocol.handle = { request in
        if request.httpMethod == "PUT" {
            successCancellation.cancel()
            return (201, ["ETag": "\"unobserved\""], Data())
        }
        throw DAVUploadProofFailure.assertion("Cancellation must not fabricate a successful proof")
    }
    let cancelledSuccess = Task { try await client.uploadFile(localURL: local, to: "/a", mode: .createIfAbsent) { _ in } }
    successCancellation.bind(cancelledSuccess)
    var cancelledAttempt = false
    do { _ = try await cancelledSuccess.value }
    catch is StorageUploadAttemptError { cancelledAttempt = true }
    try require(cancelledAttempt, "Post-request cancellation must remain proof-required")

    // A started request whose proof cannot obtain a strong revision keeps its
    // original ambiguous failure under the same explicit boundary.
    remote = nil
    includeETag = false
    DAVUploadProofProtocol.handle = { request in
        switch request.httpMethod {
        case "PUT":
            remote = bytes
            throw URLError(.networkConnectionLost)
        case "PROPFIND":
            let xml = "<D:multistatus xmlns:D=\"DAV:\"><D:response><D:href>/dav/a</D:href><D:propstat><D:prop><D:getcontentlength>\(remote?.count ?? 0)</D:getcontentlength></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response></D:multistatus>"
            return (207, [:], Data(xml.utf8))
        default: throw DAVUploadProofFailure.assertion("Unproven request must not issue another PUT")
        }
    }
    var unprovenAttempt = false
    do { _ = try await client.uploadFile(localURL: local, to: "/a", mode: .createIfAbsent) { _ in } }
    catch let attempt as StorageUploadAttemptError {
        unprovenAttempt = (attempt.underlying as? URLError)?.code == .networkConnectionLost
    }
    try require(unprovenAttempt, "Failed proof must preserve the original started-attempt error")
    print("✅ WebDAV upload proof: direct bytes, strong tags, exact PROPFIND, revision-bound Range and attempt boundaries passed")
}
