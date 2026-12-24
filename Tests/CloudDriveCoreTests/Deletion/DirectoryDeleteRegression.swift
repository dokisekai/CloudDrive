import Foundation
import CloudDriveCore
import CloudDriveStorage
import CloudDriveContracts

private enum DirectoryDeleteFailure: Error { case assertion(String) }

private final class DirectoryDeleteProtocol: URLProtocol, @unchecked Sendable {
    static var handler: ((URLRequest) throws -> (Int, [String: String], Data))?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            let (code, headers, body) = try Self.handler!(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: "HTTP/1.1", headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if !body.isEmpty { client?.urlProtocol(self, didLoad: body) }
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}

private func davMultistatus(_ entries: [(href: String, collection: Bool, etag: String?)]) -> Data {
    var xml = "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n<D:multistatus xmlns:D=\"DAV:\">"
    for entry in entries {
        xml += "<D:response><D:href>\(entry.href)</D:href><D:propstat><D:prop><D:resourcetype>"
        if entry.collection { xml += "<D:collection/>" }
        xml += "</D:resourcetype>"
        if let etag = entry.etag { xml += "<D:getetag>\(etag)</D:getetag>" }
        xml += "</D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>"
    }
    xml += "</D:multistatus>"
    return Data(xml.utf8)
}

func runDirectoryDeleteRegressionTests() async throws {
    func require(_ condition: Bool, _ message: String) throws {
        if !condition { throw DirectoryDeleteFailure.assertion(message) }
    }
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [DirectoryDeleteProtocol.self]
    let session = URLSession(configuration: config)
    defer { session.invalidateAndCancel(); DirectoryDeleteProtocol.handler = nil }
    let client = WebDAVClient(baseURL: URL(string: "https://fixture.invalid/dav")!, username: "fixture", password: "fixture", session: session)
    var requests: [URLRequest] = []
    DirectoryDeleteProtocol.handler = { request in requests.append(request); return (204, [:], Data()) }
    try await client.delete(path: "/collection", expectedETag: "\"collection-version\"")
    try require(requests.count == 1 && requests[0].httpMethod == "DELETE" && requests[0].value(forHTTPHeaderField: "If-Match") == "\"collection-version\"", "Collection deletion must issue exactly one conditional DELETE")

    // RFC 4918 §9.6.1: headers sent with a collection DELETE apply to every member.
    // A Cryptomator entry (`<enc>.c9r/`) is a non-empty collection holding `dir.c9r`,
    // whose ETag differs, so compliant servers reject a single conditional DELETE
    // (wsgidav: 207 + child 412 while deleting; Apache: hard 412 and nothing deleted).
    // The client must instead delete known sidecars by their own revision, prove the
    // collection empty, and only then unlink it — never via a strong collection tag.
    let format = CryptomatorFormat(masterkey: try VFSEncryption().generateMasterKey().0, storageClient: WebDAVStorageClient(webDAVClient: client), basePath: "/vault")
    requests = []
    var sidecarDeleted = false
    var collectionEmpty = false
    var collectionDeleted = false
    var sidecarRevision = "\"sidecar-v1\""
    let listedRevision = "\"sidecar-v1\""
    var sidecarPreflight = false
    var absentVerified = false
    let collectionHref = "/dav/vault/d/parent/entry.c9r/"
    let sidecarHref = collectionHref + "dir.c9r"
    DirectoryDeleteProtocol.handler = { request in
        requests.append(request)
        let path = request.url?.path ?? ""
        if request.httpMethod == "PROPFIND" {
            let depth = request.value(forHTTPHeaderField: "Depth")
            if path.hasSuffix("/entry.c9r/dir.c9r") {
                try require(depth == "0", "Exact sidecar preflight/absence must use Depth 0")
                if sidecarDeleted { absentVerified = true; return (404, [:], Data()) }
                sidecarPreflight = true
                return (207, [:], davMultistatus([(sidecarHref, false, sidecarRevision)]))
            }
            try require(path.hasSuffix("/entry.c9r") || path.hasSuffix("/entry.c9r/"), "Unexpected collection lookup")
            if collectionDeleted { return (404, [:], Data()) }
            if depth == "1" {
                var entries: [(href: String, collection: Bool, etag: String?)] = [(collectionHref, true, nil)]
                if !collectionEmpty {
                    entries.append((sidecarHref, false, listedRevision))
                }
                return (207, [:], davMultistatus(entries))
            }
            return (207, [:], davMultistatus([(collectionHref, true, "W/\"weak-collection\"")]))
        }
        if request.httpMethod == "DELETE", path.hasSuffix("/entry.c9r/dir.c9r") {
            try require(sidecarPreflight && sidecarRevision == listedRevision,
                        "The sidecar must be freshly checked against its own strong revision")
            try require(request.value(forHTTPHeaderField: "If-Match") == nil,
                        "Single-writer basic DELETE follows exact independent preflight")
            sidecarDeleted = true
            collectionEmpty = true
            return (204, [:], Data())
        }
        if request.httpMethod == "DELETE", path.hasSuffix("/entry.c9r") {
            try require(collectionEmpty && absentVerified, "The sidecar absence and collection emptiness must be confirmed before unlink")
            try require(request.value(forHTTPHeaderField: "If-Match") == nil,
                        "A weak collection ETag must not be promoted to If-Match")
            collectionDeleted = true
            return (204, [:], Data())
        }
        throw DirectoryDeleteFailure.assertion("Unexpected request \(request.httpMethod ?? "?") \(path)")
    }
    // Prove the negative before the healthy request: changing the member after
    // listing must reject the whole operation before any destructive dispatch.
    sidecarRevision = "\"changed-after-listing\""
    var conflict = false
    do {
        try await format.deleteItem(remotePath: "/vault/d/parent/entry.c9r", dirIdData: Data("child-id".utf8), expectedETag: "W/\"weak\"")
    } catch StorageError.serverError(let code, _) where code == 412 { conflict = true }
    try require(conflict && !sidecarDeleted && !collectionDeleted && requests.allSatisfy { $0.httpMethod == "PROPFIND" },
                "A changed sidecar must not dispatch DELETE or unlink its parent")
    requests = []
    sidecarRevision = listedRevision
    sidecarPreflight = false
    try await format.deleteItem(remotePath: "/vault/d/parent/entry.c9r", dirIdData: Data("child-id".utf8), expectedETag: "W/\"weak\"")
    let methods = requests.map { $0.httpMethod ?? "?" }
    try require(sidecarDeleted && collectionEmpty && collectionDeleted && absentVerified
                && methods == ["PROPFIND", "PROPFIND", "DELETE", "PROPFIND", "PROPFIND", "PROPFIND", "DELETE"],
                "Encrypted directory deletion must observe sidecar version, DELETE once, prove absence and emptiness, then unlink: \(methods)")

    requests = []
    DirectoryDeleteProtocol.handler = { request in requests.append(request); throw URLError(.networkConnectionLost) }
    var uncertain = false
    do { try await client.delete(path: "/collection", expectedETag: nil) }
    catch StorageError.indeterminateMutation { uncertain = true }
    try require(uncertain && requests.count == 1, "An unknown collection DELETE outcome must be surfaced without network retry")
    print("✅ Single-request collection deletion and encrypted unlink regressions passed")
}
