import Foundation
import CloudDriveContracts
import CloudDriveStorage

private struct OneDriveRegressionFailure: Error, CustomStringConvertible {
    let description: String
}

private func oneDriveCheck(_ condition: Bool, _ description: String) throws {
    guard condition else { throw OneDriveRegressionFailure(description: description) }
}

/// All requests intercepted locally; this suite must not require a cloud
/// account or use real Microsoft credentials or user vault content.
private final class OneDriveMockProtocol: URLProtocol {
    typealias Reply = (Int, [String: String], Data)
    static let lock = NSLock()
    static var handler: ((URLRequest) throws -> Reply)?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            let handler = Self.lock.withLock { Self.handler }
            guard let handler, let url = request.url else {
                throw OneDriveRegressionFailure(description: "missing fixture handler")
            }
            let (status, headers, bytes) = try handler(request)
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: bytes)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}

private final class OneDriveRequests: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []
    func record(_ request: URLRequest) {
        lock.withLock { entries.append((request.httpMethod ?? "") + " " + (request.url?.absoluteString ?? "")) }
    }
    var count: Int { lock.withLock { entries.count } }
}

private func oneDriveBody(_ request: URLRequest) -> Data {
    if let data = request.httpBody { return data }
    guard let stream = request.httpBodyStream else { return Data() }
    stream.open()
    defer { stream.close() }
    var data = Data()
    let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 64 * 1024)
    defer { buffer.deallocate() }
    while true {
        let n = stream.read(buffer, maxLength: 64 * 1024)
        if n <= 0 { break }
        data.append(buffer, count: n)
    }
    return data
}

public func runOneDriveRegression() async throws {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [OneDriveMockProtocol.self]
    // Even configured default Authorization must not reach signed URLs.
    configuration.httpAdditionalHeaders = ["Authorization": "Bearer forbidden-default"]
    let injected = URLSession(configuration: configuration)
    defer {
        injected.invalidateAndCancel()
        OneDriveMockProtocol.lock.withLock { OneDriveMockProtocol.handler = nil }
    }
    let client = OneDriveStorageClient(accessToken: { "mock-access-token" }, rootPath: "/Vault", session: injected)
    let requests = OneDriveRequests()
    let directory = #"{"id":"parent","name":"Vault","folder":{},"size":0,"eTag":"\"parent\""}"#
    let file = #"{"id":"file-id","name":"A #.bin","file":{},"size":3,"eTag":"\"original\""}"#
    let uploaded = #"{"id":"new-id","name":"upload.bin","file":{},"size":3,"eTag":"\"new\"","parentReference":{"id":"parent"}}"#
    let graph = "https://graph.microsoft.com"
    let signed = "https://fixture.invalid"
    func reply(_ status: Int, _ text: String = "") -> OneDriveMockProtocol.Reply {
        (status, ["Content-Type": "application/json"], Data(text.utf8))
    }
    func install(_ handler: @escaping (URLRequest) throws -> OneDriveMockProtocol.Reply) {
        OneDriveMockProtocol.lock.withLock {
            OneDriveMockProtocol.handler = { request in
                requests.record(request)
                if request.url?.host == "graph.microsoft.com" {
                    try oneDriveCheck(request.value(forHTTPHeaderField: "Authorization") == "Bearer mock-access-token", "Graph missing proper bearer")
                } else {
                    try oneDriveCheck(request.value(forHTTPHeaderField: "Authorization") == nil, "signed URL received bearer")
                }
                return try handler(request)
            }
        }
    }

    install { request in
        let url = request.url!.absoluteString
        if url == graph + "/v1.0/me/drive/root:/Vault" { return reply(200, directory) }
        if url == graph + "/v1.0/me/drive/items/parent/children" {
            return reply(200, #"{"value":["# + file + #"],"@odata.nextLink":"https://graph.microsoft.com/v1.0/me/drive/items/parent/children?$skiptoken=second"}"#)
        }
        if url.contains("$skiptoken=second") {
            return reply(200, #"{"value":[{"id":"sub","name":"Folder","folder":{},"size":0}]}"#)
        }
        if url == graph + "/v1.0/me/drive/root:/Vault/A%20%23.bin" { return reply(200, file) }
        throw OneDriveRegressionFailure(description: "unexpected list request")
    }
    let listing = try await client.listDirectory(path: "/")
    try oneDriveCheck(listing.count == 2 && listing[0].path == "/A #.bin" &&
                      listing[0].etag == "\"original\"" && listing[1].isDirectory, "pagination/path/metadata")
    let found = try await client.currentResource(path: "/A #.bin")
    try oneDriveCheck(found?.contentLength == 3, "escaped path lookup")
    print("OneDrive PASS paginated metadata and encoded path")

    install { request in
        let url = request.url!.absoluteString
        if url == graph + "/v1.0/me/drive/root:/Vault" { return reply(200, directory) }
        if url.hasSuffix("/children") {
            return reply(200, #"{"value":[],"@odata.nextLink":"https://fixture.invalid/stolen"}"#)
        }
        throw OneDriveRegressionFailure(description: "foreign next link dispatched")
    }
    let before = requests.count
    do {
        _ = try await client.listDirectory(path: "/")
        throw OneDriveRegressionFailure(description: "foreign next link accepted")
    } catch let error as StorageError { try oneDriveCheck(error.statusCode == 502, "foreign next link failure") }
    try oneDriveCheck(requests.count == before + 2, "foreign next link sent a request")

    let local = FileManager.default.temporaryDirectory.appendingPathComponent("onedrive-fixture-" + UUID().uuidString)
    try Data([1, 2, 3]).write(to: local)
    defer { try? FileManager.default.removeItem(at: local) }
    install { request in
        let url = request.url!.absoluteString
        if url == graph + "/v1.0/me/drive/root:/Vault" { return reply(200, directory) }
        if url.hasSuffix("/items/parent:/upload.bin:/createUploadSession") {
            let json = try JSONSerialization.jsonObject(with: oneDriveBody(request)) as? [String: Any]
            let item = json?["item"] as? [String: String]
            try oneDriveCheck(request.httpMethod == "POST" && item?["@microsoft.graph.conflictBehavior"] == "fail",
                              "create-only upload session conflict behavior")
            return reply(200, #"{"uploadUrl":"https://fixture.invalid/upload?opaque=abc"}"#)
        }
        if url == signed + "/upload?opaque=abc" {
            try oneDriveCheck(request.httpMethod == "PUT" && request.value(forHTTPHeaderField: "Content-Range") == "bytes 0-2/3" &&
                              oneDriveBody(request) == Data([1,2,3]), "upload range/body")
            return reply(201, uploaded)
        }
        throw OneDriveRegressionFailure(description: "unexpected upload request")
    }
    let revision = try await client.uploadFile(localURL: local, to: "/upload.bin", mode: .createIfAbsent, progress: { _ in })
    try oneDriveCheck(revision == "\"new\"", "upload receipt revision")

    install { request in
        let url = request.url!.absoluteString
        if url == graph + "/v1.0/me/drive/root:/Vault" { return reply(200, directory) }
        if url.hasSuffix("createUploadSession") { return reply(200, #"{"uploadUrl":"https://fixture.invalid/upload?opaque=abc"}"#) }
        if url == signed + "/upload?opaque=abc" { return reply(409, #"{"error":{"code":"nameAlreadyExists"}}"#) }
        throw OneDriveRegressionFailure(description: "unexpected conflict request")
    }
    do {
        _ = try await client.uploadFile(localURL: local, to: "/upload.bin", mode: .createIfAbsent, progress: { _ in })
        throw OneDriveRegressionFailure(description: "create-only collision accepted")
    } catch let error as StorageError {
        try oneDriveCheck(error.isPreconditionFailure, "conflict maps to 412")
    }
    print("OneDrive PASS create-only upload, signed URL isolation, late collision")

    let signedFile = #"{"id":"new-id","name":"upload.bin","file":{},"size":3,"eTag":"\"new\"","@microsoft.graph.downloadUrl":"https://fixture.invalid/read?opaque=abc"}"#
    install { request in
        let url = request.url!.absoluteString
        if url.contains("/Vault/upload.bin?") { return reply(200, signedFile) }
        if url == signed + "/read?opaque=abc" {
            return (200, ["Content-Type":"application/octet-stream", "Content-Length":"3"], Data([4,5,6]))
        }
        throw OneDriveRegressionFailure(description: "unexpected signed read request")
    }
    let destination = FileManager.default.temporaryDirectory.appendingPathComponent("onedrive-download-fixture-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: destination) }
    let delivered = try await client.downloadFile(path: "/upload.bin", to: destination, expectedETag: nil, maximumBytes: 3, progress: {_ in})
    let downloaded = try Data(contentsOf: destination)
    try oneDriveCheck(delivered == nil && downloaded == Data([4,5,6]), "signed download bytes without fake revision")
    print("OneDrive PASS signed download and no fabricated revision")

    let large = FileManager.default.temporaryDirectory.appendingPathComponent("onedrive-multichunk-fixture-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: large) }
    try Data(repeating: 0x71, count: 10 * 1024 * 1024 + 3).write(to: large)
    install { request in
        let url = request.url!.absoluteString
        if url == graph + "/v1.0/me/drive/root:/Vault" { return reply(200, directory) }
        if url.hasSuffix("/items/parent:/multi.bin:/createUploadSession") {
            return reply(200, #"{"uploadUrl":"https://fixture.invalid/multi"}"#)
        }
        if url == signed + "/multi" {
            let range = request.value(forHTTPHeaderField: "Content-Range") ?? ""
            if range == "bytes 0-10485759/10485763" {
                try oneDriveCheck(oneDriveBody(request).count == 10485760, "first fragment size")
                return reply(202, #"{"nextExpectedRanges":["10485760-"]}"#)
            }
            if range == "bytes 10485760-10485762/10485763" {
                try oneDriveCheck(oneDriveBody(request) == Data([0x71,0x71,0x71]), "final fragment bytes")
                return reply(201, #"{"id":"multi-id","name":"multi.bin","file":{},"size":10485763,"eTag":"\"complete\"","parentReference":{"id":"parent"}}"#)
            }
        }
        throw OneDriveRegressionFailure(description: "unexpected multichunk request")
    }
    var progress: [Double] = []
    let multiETag = try await client.uploadFile(localURL: large, to: "/multi.bin", mode: .createIfAbsent) { progress.append($0) }
    try oneDriveCheck(multiETag == "\"complete\"" && progress.first == 0 && progress.last == 1 &&
                      progress.dropLast().contains(where: { $0 > 0 && $0 < 1 }), "multi-fragment progress and receipt")
    print("OneDrive PASS 10 MiB fragments and intermediate progress")

    install { request in
        let url = request.url!.absoluteString
        if url.hasSuffix("/root:/Vault") { return reply(200, directory) }
        if url.hasSuffix("/root:/Vault/NewFolder") { return reply(404) }
        if url.hasSuffix("/items/parent/children") && request.httpMethod == "POST" {
            let json = try JSONSerialization.jsonObject(with: oneDriveBody(request)) as? [String: Any]
            try oneDriveCheck(json?["name"] as? String == "NewFolder" &&
                              json?["@microsoft.graph.conflictBehavior"] as? String == "fail", "folder create payload")
            return reply(201, #"{"id":"new-folder","name":"NewFolder","folder":{},"size":0}"#)
        }
        throw OneDriveRegressionFailure(description: "unexpected directory creation request")
    }
    try await client.createDirectory(path: "/NewFolder")
    print("OneDrive PASS exclusive folder creation")

    let oldCount = requests.count
    do {
        _ = try await client.uploadFile(localURL: local, to: "/upload.bin", mode: .replace(expectedETag: "\"old\""), progress: {_ in})
        throw OneDriveRegressionFailure(description: "unqualified conditional overwrite accepted")
    } catch StorageError.notSupported {}
    do {
        _ = try await client.downloadFile(path: "/upload.bin", to: local, expectedETag: "\"old\"", progress: {_ in})
        throw OneDriveRegressionFailure(description: "unqualified pinned download accepted")
    } catch StorageError.notSupported {}
    do {
        _ = try await client.currentResource(path: "/../escape")
        throw OneDriveRegressionFailure(description: "traversal accepted")
    } catch StorageError.invalidOperation {}
    try oneDriveCheck(requests.count == oldCount && !client.supportsProductionVaultTrash &&
                      !client.supportsManagedFileMovePhases && !client.capabilities.supportsRandomAccessDownload,
                      "unqualified capabilities fail closed without requests")


    let aliasCount = requests.count
    do {
        try await client.move(from: "/Folder", to: "/folder")
        throw OneDriveRegressionFailure(description: "unqualified case-only rename accepted")
    } catch StorageError.notSupported {}
    do {
        try await client.move(from: "/Folder", to: "/FOLDER/sub")
        throw OneDriveRegressionFailure(description: "descendant move accepted")
    } catch StorageError.invalidOperation {}
    do {
        try await client.copy(from: "/Folder", to: "/FOLDER/sub")
        throw OneDriveRegressionFailure(description: "descendant copy accepted")
    } catch StorageError.invalidOperation {}
    try oneDriveCheck(requests.count == aliasCount, "case-insensitive descendant guard made a remote request")

    var deleted = false
    var deleteCalls = 0
    install { request in
        let url = request.url!.absoluteString
        if url.hasSuffix("/Vault/A%20%23.bin") { return deleted ? reply(404) : reply(200, file) }
        if url.hasSuffix("/items/file-id") && request.httpMethod == "DELETE" {
            try oneDriveCheck(request.value(forHTTPHeaderField: "If-Match") == "\"original\"", "delete condition lost")
            deleted = true; deleteCalls += 1
            return reply(204)
        }
        throw OneDriveRegressionFailure(description: "unexpected delete request")
    }
    do {
        try await client.delete(path: "/A #.bin", expectedETag: "\"stale\"")
        throw OneDriveRegressionFailure(description: "stale delete accepted")
    } catch let error as StorageError { try oneDriveCheck(error.isPreconditionFailure, "stale deletion conflict") }
    try await client.delete(path: "/A #.bin", expectedETag: "\"original\"")
    try await client.delete(path: "/A #.bin")
    let remains = try await client.exists(path: "/A #.bin")
    try oneDriveCheck(deleteCalls == 1 && !remains, "idempotent delete absence")
    print("OneDrive PASS conditional delete, repeated absent delete, path proof")

    // A replacement can appear at the same path while a previously selected
    // item is being deleted. The driver must never delete the replacement.
    var replaced = false
    var replacementDeletes = 0
    let replacement = #"{"id":"new-id","name":"A #.bin","file":{},"size":3,"eTag":"\"new\""}"#
    install { request in
        let url = request.url!.absoluteString
        if url.hasSuffix("/Vault/A%20%23.bin") { return reply(200, replaced ? replacement : file) }
        if url.hasSuffix("/items/file-id") && request.httpMethod == "DELETE" {
            replaced = true; replacementDeletes += 1
            return reply(204)
        }
        throw OneDriveRegressionFailure(description: "replacement incorrectly deleted")
    }
    do {
        try await client.delete(path: "/A #.bin", expectedETag: "\"original\"")
        throw OneDriveRegressionFailure(description: "replacement presence treated as absent")
    } catch StorageError.indeterminateMutation {}
    try oneDriveCheck(replacementDeletes == 1, "delete retried against replacement")

    var movedFlag = false
    let movedItem = #"{"id":"file-id","name":"moved.bin","file":{},"size":3,"eTag":"\"moved\"","parentReference":{"id":"parent"}}"#
    install { request in
        let url = request.url!.absoluteString
        if url.hasSuffix("/Vault/A%20%23.bin") { return movedFlag ? reply(404) : reply(200, file) }
        if url.hasSuffix("/Vault/moved.bin") { return movedFlag ? reply(200, movedItem) : reply(404) }
        if url.hasSuffix("/Vault") { return reply(200, directory) }
        if url.hasSuffix("/items/file-id") && request.httpMethod == "PATCH" {
            try oneDriveCheck(request.value(forHTTPHeaderField: "If-Match") == "\"original\"", "move condition lost")
            movedFlag = true
            return reply(200, movedItem)
        }
        throw OneDriveRegressionFailure(description: "unexpected move request")
    }
    let moved = try await client.moveWithRevision(from: "/A #.bin", to: "/moved.bin", expectedETag: "\"original\"")
    try oneDriveCheck(moved == "\"moved\"", "move result revision")
    print("OneDrive PASS conditional move identity and post-state proof")

    let sourceDownload = #"{"id":"file-id","name":"A #.bin","file":{},"size":3,"eTag":"\"original\"","@microsoft.graph.downloadUrl":"https://fixture.invalid/copy-source"}"#
    install { request in
        let url = request.url!.absoluteString
        if url.hasSuffix("/Vault/A%20%23.bin") { return reply(200, file) }
        if url.contains("/Vault/A%20%23.bin?") { return reply(200, sourceDownload) }
        if url.hasSuffix("/Vault/copied.bin") { return reply(404) }
        if url.hasSuffix("/Vault") { return reply(200, directory) }
        if url == signed + "/copy-source" {
            return (200, ["Content-Type":"application/octet-stream","Content-Length":"3"], Data([7,8,9]))
        }
        if url.hasSuffix("/items/parent:/copied.bin:/createUploadSession") {
            return reply(200, #"{"uploadUrl":"https://fixture.invalid/copy-dst"}"#)
        }
        if url == signed + "/copy-dst" {
            try oneDriveCheck(oneDriveBody(request) == Data([7,8,9]), "copied bytes")
            return reply(201, #"{"id":"copy-id","name":"copied.bin","file":{},"size":3,"eTag":"\"copied\"","parentReference":{"id":"parent"}}"#)
        }
        throw OneDriveRegressionFailure(description: "unexpected raw copy request")
    }
    let copied = try await client.copy(from: "/A #.bin", to: "/copied.bin", expectedETag: nil)
    try oneDriveCheck(copied == "\"copied\"", "raw copy destination receipt")

    // Directory copy has already published an exclusive wrapper when a child
    // fails. The result must be indeterminate, not a falsely clean rejection.
    let folderItem = #"{"id":"source-folder","name":"Folder","folder":{},"eTag":"\"folder\""}"#
    var wrapperCreated = false
    install { request in
        let url = request.url!.absoluteString
        if url.hasSuffix("/Vault/Folder") { return reply(200, folderItem) }
        if url.hasSuffix("/Vault/Duplicate") { return reply(404) }
        if url.hasSuffix("/items/source-folder/children") {
            return reply(200, #"{"value":[{"id":"child-id","name":"child","file":{},"size":1}]}"#)
        }
        if url.hasSuffix("/Vault") { return reply(200, directory) }
        if url.hasSuffix("/items/parent/children") && request.httpMethod == "POST" {
            wrapperCreated = true
            return reply(201, #"{"id":"duplicate-id","name":"Duplicate","folder":{},"size":0}"#)
        }
        if url.hasSuffix("/Vault/Folder/child") { return reply(403) }
        throw OneDriveRegressionFailure(description: "unexpected partial copy cleanup or request")
    }
    do {
        try await client.copy(from: "/Folder", to: "/Duplicate")
        throw OneDriveRegressionFailure(description: "partial directory copy reported success")
    } catch StorageError.indeterminateMutation {}
    try oneDriveCheck(wrapperCreated, "partial copy fixture did not publish destination wrapper")
    print("OneDrive PASS raw file copy receipt, descendant rejection and directory partial result")
}
