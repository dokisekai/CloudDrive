import Foundation
import Darwin
import CryptoKit
import CloudDriveContracts
#if !DROPBOX_STANDALONE
import CloudDriveStorage
#endif

private struct DropboxRegressionFailure: Error, CustomStringConvertible {
    let description: String
}
private func dropboxRequire(_ condition: Bool, _ description: String) throws {
    guard condition else { throw DropboxRegressionFailure(description: description) }
}

private final class DropboxFixtureProtocol: URLProtocol {
    typealias Handler = (URLRequest) throws -> (Int, [String: String], Data)
    private static let lock = NSLock()
    private static var handler: Handler?
    static func install(_ handler: Handler?) { lock.withLock { self.handler = handler } }
    static func respond(_ request: URLRequest) throws -> (Int, [String: String], Data) {
        guard let handler = lock.withLock({ self.handler }) else { throw DropboxRegressionFailure(description: "Unexpected Dropbox request") }
        return try handler(request)
    }
    override class func canInit(with request: URLRequest) -> Bool {
        ["api.dropboxapi.com", "content.dropboxapi.com"].contains(request.url?.host ?? "") &&
        request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-only-token"
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            let (status, headers, data) = try Self.respond(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}

/// Real HTTP receiver for SDK calls. SwiftyDropbox creates its own ephemeral
/// URLSession and offers no URLProtocol injection, so exercise its serializer,
/// delegate and transport over a loopback-only TCP socket.
private final class DropboxLoopbackFixture: @unchecked Sendable {
    let port: UInt16
    private let fd: Int32
    private let queue = DispatchQueue(label: "clouddrive.dropbox.fixture")
    private let lock = NSLock()
    private var stopped = false
    private var failure: String?

    init() throws {
        let sock = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard sock >= 0 else { throw DropboxRegressionFailure(description: "Fixture socket failed") }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(sock, $0, &len) }
        }
        guard bound == 0, named == 0, Darwin.listen(sock, 8) == 0 else {
            Darwin.close(sock); throw DropboxRegressionFailure(description: "Fixture bind failed")
        }
        fd = sock
        port = UInt16(bigEndian: addr.sin_port)
        queue.async { self.serve() }
    }
    func stop() {
        let shouldStop = lock.withLock { () -> Bool in
            if stopped { return false }
            stopped = true
            return true
        }
        if shouldStop { _ = Darwin.shutdown(fd, SHUT_RDWR); Darwin.close(fd) }
        if let failure = lock.withLock({ self.failure }) { print("Dropbox loopback fixture: \(failure)") }
    }
    private func serve() {
        while !lock.withLock({ stopped }) {
            let client = Darwin.accept(fd, nil, nil)
            if client < 0 { return }
            handle(client)
            Darwin.close(client)
        }
    }
    private func send(_ data: Data, to socket: Int32) throws {
        var offset = 0
        while offset < data.count {
            let written = data.withUnsafeBytes { buffer in
                Darwin.send(socket, buffer.baseAddress!.advanced(by: offset), data.count - offset, 0)
            }
            guard written > 0 else { throw DropboxRegressionFailure(description: "Fixture write failed") }
            offset += written
        }
    }
    private func handle(_ socket: Int32) {
        var noSignal: Int32 = 1
        setsockopt(socket, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
        var timeout = timeval(tv_sec: 15, tv_usec: 0)
        setsockopt(socket, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        do {
            var buffer = Data()
            var readBuffer = [UInt8](repeating: 0, count: 64 * 1024)
            let separator = Data([13, 10, 13, 10])
            func readMore() throws {
                let n = Darwin.recv(socket, &readBuffer, readBuffer.count, 0)
                guard n > 0 else { throw DropboxRegressionFailure(description: "Fixture receive failed") }
                buffer.append(contentsOf: readBuffer.prefix(n))
            }
            while buffer.range(of: separator) == nil {
                try readMore()
                guard buffer.count <= 256 * 1024 else { throw DropboxRegressionFailure(description: "Fixture header too large") }
            }
            guard let marker = buffer.range(of: separator),
                  let text = String(data: buffer.prefix(upTo: marker.lowerBound), encoding: .utf8) else {
                throw DropboxRegressionFailure(description: "Invalid fixture header")
            }
            let lines = text.components(separatedBy: "\r\n")
            let start = lines.first?.split(separator: " ") ?? []
            guard start.count == 3,
                  let url = URL(string: "http://127.0.0.1:\(port)" + String(start[1])) else {
                throw DropboxRegressionFailure(description: "Invalid fixture request line")
            }
            var request = URLRequest(url: url)
            request.httpMethod = String(start[0])
            for line in lines.dropFirst() {
                guard let colon = line.firstIndex(of: ":") else { continue }
                request.setValue(String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces),
                                 forHTTPHeaderField: String(line[..<colon]))
            }
            buffer.removeSubrange(buffer.startIndex..<marker.upperBound)
            if request.value(forHTTPHeaderField: "Expect")?.lowercased() == "100-continue" {
                try send(Data("HTTP/1.1 100 Continue\r\n\r\n".utf8), to: socket)
            }
            let length = Int(request.value(forHTTPHeaderField: "Content-Length") ?? "0") ?? -1
            guard length >= 0, length <= 32 * 1024 * 1024,
                  request.value(forHTTPHeaderField: "Transfer-Encoding") == nil else {
                throw DropboxRegressionFailure(description: "Unsupported fixture body framing")
            }
            while buffer.count < length { try readMore() }
            request.httpBody = Data(buffer.prefix(length))
            let (status, headers, body) = try DropboxFixtureProtocol.respond(request)
            var response = "HTTP/1.1 \(status) Fixture\r\nConnection: close\r\n"
            for (name, value) in headers where name.lowercased() != "content-length" { response += "\(name): \(value)\r\n" }
            response += "Content-Length: \(body.count)\r\n\r\n"
            // A canceled SDK request may close its connection before the
            // fixture sends the response; the request assertions already ran.
            try? send(Data(response.utf8), to: socket)
            try? send(body, to: socket)
        } catch {
            lock.withLock { failure = String(describing: error) }
            try? send(Data("HTTP/1.1 500 Fixture Error\r\nConnection: close\r\nContent-Length: 0\r\n\r\n".utf8), to: socket)
        }
    }
}

private final class DropboxFixtureSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var signaled = false
    func signal() { lock.withLock { signaled = true } }
    var isSet: Bool { lock.withLock { signaled } }
}

private func dropboxJSON(_ value: Any) throws -> Data { try JSONSerialization.data(withJSONObject: value) }
private func dropboxArgs(_ request: URLRequest) throws -> [String: Any] {
    if let header = request.value(forHTTPHeaderField: "Dropbox-API-Arg"),
       let data = header.data(using: .utf8),
       let value = try JSONSerialization.jsonObject(with: data) as? [String: Any] { return value }
    if let data = request.httpBody,
       let value = try JSONSerialization.jsonObject(with: data) as? [String: Any] { return value }
    if let stream = request.httpBodyStream {
        stream.open()
        defer { stream.close() }
        var output = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count >= 0 else { throw DropboxRegressionFailure(description: "Invalid request body") }
            if count == 0 { break }
            output.append(contentsOf: buffer.prefix(count))
        }
        if let value = try JSONSerialization.jsonObject(with: output) as? [String: Any] { return value }
    }
    throw DropboxRegressionFailure(description: "Missing Dropbox request arguments")
}
private func dropboxMeta(_ path: String, revision: String? = nil, length: Int = 3, tagged: Bool = true) -> [String: Any] {
    var meta: [String: Any] = ["name": (path as NSString).lastPathComponent, "path_lower": path.lowercased(),
                               "path_display": path, "id": "id:fixture"]
    if tagged { meta[".tag"] = revision == nil ? "folder" : "file" }
    if let revision {
        meta["rev"] = revision; meta["size"] = length
        meta["client_modified"] = "2026-12-24T01:00:00Z"
        meta["server_modified"] = "2026-12-24T01:00:00Z"
    }
    return meta
}

/// Exercises actual API request encoding, conditional write guards and pagination
/// without credentials/network or modifying any vault.
public func runDropboxStorageRegressionTests() async throws {
    let fixture = try DropboxLoopbackFixture()
    defer { fixture.stop() }
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [DropboxFixtureProtocol.self]
    let session = URLSession(configuration: configuration)
    defer { DropboxFixtureProtocol.install(nil); session.invalidateAndCancel() }
    let client = DropboxStorageClient.isolatedRegressionClient(port: fixture.port, rootPath: "/Vault", session: session)
    let path = "/sample.c9r", physical = "/Vault" + path, rev = "0123456789abcdef", quoted = "\"0123456789abcdef\""
    let local = FileManager.default.temporaryDirectory.appendingPathComponent("clouddrive-dropbox-regression-" + UUID().uuidString)
    try Data([1, 2, 3]).write(to: local)
    defer { try? FileManager.default.removeItem(at: local) }

    func verifyRequest(_ request: URLRequest) throws {
        try dropboxRequire(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-only-token", "Missing OAuth bearer")
        let isSDK = request.url?.host == "127.0.0.1" && request.url?.port == Int(fixture.port)
        let isDownloadFallback = request.url?.path == "/2/files/download" && request.url?.scheme == "https" && request.url?.host == "content.dropboxapi.com"
        try dropboxRequire(isSDK || isDownloadFallback, "Unexpected origin")
        if isSDK {
            try dropboxRequire(request.value(forHTTPHeaderField: "User-Agent")?.contains("OfficialDropboxSwiftSDK") == true, "Request did not use official SDK")
        }
    }
    let ok = ["Content-Type": "application/json"]
    let conflict = try dropboxJSON(["error": [".tag": "path", "reason": [".tag": "conflict", "conflict": [".tag": "file"]], "upload_session_id": "fixture-session"]])
    DropboxFixtureProtocol.install { request in
        try verifyRequest(request)
        let args = try dropboxArgs(request)
        switch request.url?.path {
        case "/2/files/get_metadata":
            return (200, ok, try dropboxJSON(dropboxMeta("/Vault")))
        case "/2/files/list_folder":
            try dropboxRequire(args["path"] as? String == "/Vault" && args["recursive"] as? Bool == false, "Wrong list root")
            return (200, ok, try dropboxJSON(["entries": [dropboxMeta(physical, revision: rev)], "cursor": "page-2", "has_more": true]))
        case "/2/files/list_folder/continue":
            try dropboxRequire(args["cursor"] as? String == "page-2", "Wrong cursor")
            return (200, ok, try dropboxJSON(["entries": [dropboxMeta("/Vault/sub")], "cursor": "done", "has_more": false]))
        default: throw DropboxRegressionFailure(description: "Unexpected list route")
        }
    }
    let listed = try await client.listDirectory(path: "/")
    try dropboxRequire(listed.map(\.path) == [path, "/sub"] && listed.first?.etag == quoted && listed.last?.isDirectory == true, "Pagination/revision mismatch")
    try dropboxRequire(!client.supportsProductionVaultTrash && !client.supportsManagedFileMovePhases && !client.capabilities.supportsServerSideMove, "Unqualified capability advertised")

    DropboxFixtureProtocol.install { request in
        try verifyRequest(request)
        let args = try dropboxArgs(request)
        if request.url?.path == "/2/files/get_metadata" {
            try dropboxRequire(args["path"] as? String == "/Vault", "Wrong parent")
            return (200, ok, try dropboxJSON(dropboxMeta("/Vault")))
        }
        try dropboxRequire(request.url?.path == "/2/files/upload", "Wrong upload route")
        try dropboxRequire(args["path"] as? String == physical && (args["mode"] as? [String: String])?[".tag"] == "add" &&
                           args["strict_conflict"] as? Bool == true && args["autorename"] as? Bool == false,
                           "Create-if-absent must use atomic strict add")
        return (409, ok, conflict)
    }
    do {
        _ = try await client.uploadFile(localURL: local, to: path, mode: .createIfAbsent) { _ in }
        throw DropboxRegressionFailure(description: "Atomic create conflict was ignored")
    } catch let error as StorageError { try dropboxRequire(error.isPreconditionFailure, "Dropbox conflict not mapped to 412") }

    DropboxFixtureProtocol.install { request in
        try verifyRequest(request)
        let args = try dropboxArgs(request)
        if request.url?.path == "/2/files/get_metadata" { return (200, ok, try dropboxJSON(dropboxMeta("/Vault"))) }
        let mode = args["mode"] as? [String: String]
        try dropboxRequire(mode?[".tag"] == "update" && mode?["update"] == rev && args["strict_conflict"] as? Bool == true,
                           "Versioned write lost original revision")
        return (200, ok, try dropboxJSON(dropboxMeta(physical, revision: "0123456789abcdef1", tagged: false)))
    }
    let returned = try await client.uploadFile(localURL: local, to: path, mode: .replace(expectedETag: quoted)) { _ in }
    try dropboxRequire(returned == "\"0123456789abcdef1\"", "Upload result did not carry committed revision")

    DropboxFixtureProtocol.install { request in
        try verifyRequest(request)
        let args = try dropboxArgs(request)
        try dropboxRequire(args["path"] as? String == physical, "Wrong delete path")
        if request.url?.path == "/2/files/get_metadata" { return (200, ok, try dropboxJSON(dropboxMeta(physical, revision: rev))) }
        try dropboxRequire(request.url?.path == "/2/files/delete_v2" && args["parent_rev"] as? String == rev, "Delete missing native condition")
        return (200, ok, try dropboxJSON(["metadata": dropboxMeta(physical, revision: rev)]))
    }
    try await client.delete(path: path, expectedETag: quoted)

    DropboxFixtureProtocol.install { request in
        try verifyRequest(request)
        let args = try dropboxArgs(request)
        if request.url?.path == "/2/files/get_metadata" {
            let requested = args["path"] as? String
            if requested == physical { return (200, ok, try dropboxJSON(dropboxMeta(physical, revision: rev))) }
            if requested == "/Vault" { return (200, ok, try dropboxJSON(dropboxMeta("/Vault"))) }
            throw DropboxRegressionFailure(description: "Unexpected relocation metadata")
        }
        try dropboxRequire(["/2/files/move_v2", "/2/files/copy_v2"].contains(request.url?.path ?? "") &&
                           args["from_path"] as? String == physical && args["to_path"] as? String == "/Vault/new.c9r" &&
                           args["autorename"] as? Bool == false, "Native relocation lost exact target")
        return (200, ok, try dropboxJSON(["metadata": dropboxMeta("/Vault/new.c9r", revision: rev)]))
    }
    try await client.move(from: path, to: "/new.c9r")
    try await client.copy(from: path, to: "/new.c9r")

    DropboxFixtureProtocol.install { _ in throw DropboxRegressionFailure(description: "Conditional relocation must not dispatch") }
    do {
        try await client.move(from: path, to: "/new.c9r", expectedETag: quoted)
        throw DropboxRegressionFailure(description: "Conditional relocation silently downgraded")
    } catch StorageError.notSupported {}
    do {
        _ = try await client.currentResource(path: "/../outside")
        throw DropboxRegressionFailure(description: "Traversal escaped configured root")
    } catch StorageError.invalidOperation {}

    DropboxFixtureProtocol.install { request in
        try verifyRequest(request)
        return (200, ok, try dropboxJSON(dropboxMeta("/Vault/SAMPLE.c9r", revision: rev)))
    }
    do {
        _ = try await client.currentResource(path: path)
        throw DropboxRegressionFailure(description: "Case-insensitive alias returned foreign encrypted name")
    } catch let error as StorageError { try dropboxRequire(error.isPreconditionFailure, "Unexpected alias rejection") }

    DropboxFixtureProtocol.install { request in
        try verifyRequest(request)
        return (409, ok, try dropboxJSON(["error": [".tag": "path", "path": [".tag": "not_found"]]]))
    }
    let missing = try await client.exists(path: path)
    try dropboxRequire(!missing, "Structured not_found not recognized")

    DropboxFixtureProtocol.install { request in
        try verifyRequest(request)
        return (429, ["Retry-After": "17"], try dropboxJSON(["error": ["reason": [".tag": "too_many_requests"], "retry_after": 17]]))
    }
    do {
        _ = try await client.currentResource(path: path)
        throw DropboxRegressionFailure(description: "Throttling treated as success")
    } catch { try dropboxRequire(client.retryAfter(for: error) == 17, "Retry-After lost") }
    // Directory create response is concrete FolderMetadata, not a tagged union.
    DropboxFixtureProtocol.install { request in
        try verifyRequest(request)
        let args = try dropboxArgs(request)
        if request.url?.path == "/2/files/get_metadata" { return (200, ok, try dropboxJSON(dropboxMeta("/Vault"))) }
        try dropboxRequire(request.url?.path == "/2/files/create_folder_v2" && args["path"] as? String == "/Vault/dir" &&
                           args["autorename"] as? Bool == false, "Create folder lost exact name")
        return (200, ok, try dropboxJSON(["metadata": dropboxMeta("/Vault/dir", tagged: false)]))
    }
    try await client.createDirectory(path: "/dir")

    // Ensure final upload session commit retains the original revision and
    // correct offset, without claiming durable cross-launch resumability.
    let chunkSize = 8 * 1024 * 1024
    let uploadLength = 2 * chunkSize + 1
    try Data(repeating: 7, count: uploadLength).write(to: local)
    DropboxFixtureProtocol.install { request in
        try verifyRequest(request)
        let args = try dropboxArgs(request)
        switch request.url?.path {
        case "/2/files/get_metadata":
            return (200, ok, try dropboxJSON(dropboxMeta("/Vault")))
        case "/2/files/upload_session/start":
            try dropboxRequire(args["close"] as? Bool == false, "Session start prematurely closed")
            return (200, ok, try dropboxJSON(["session_id": "fixture-session"]))
        case "/2/files/upload_session/append_v2":
            let cursor = args["cursor"] as? [String: Any]
            try dropboxRequire(cursor?["session_id"] as? String == "fixture-session" && cursor?["offset"] as? Int == chunkSize,
                               "Chunk append offset mismatch")
            return (200, ok, Data("null".utf8))
        case "/2/files/upload_session/finish":
            let cursor = args["cursor"] as? [String: Any]
            let commit = args["commit"] as? [String: Any]
            let mode = commit?["mode"] as? [String: String]
            try dropboxRequire(cursor?["offset"] as? Int == 2 * chunkSize && mode?["update"] == rev &&
                               commit?["strict_conflict"] as? Bool == true && commit?["autorename"] as? Bool == false,
                               "Final session commit lost original guard")
            return (200, ok, try dropboxJSON(dropboxMeta(physical, revision: "0123456789abcdef1", length: uploadLength, tagged: false)))
        default: throw DropboxRegressionFailure(description: "Unexpected session route")
        }
    }
    let finalRevision = try await client.uploadFile(localURL: local, to: path, mode: .replace(expectedETag: quoted)) { _ in }
    try dropboxRequire(finalRevision == "\"0123456789abcdef1\"", "Final session revision mismatch")

    let destination = local.appendingPathExtension("download")
    defer { try? FileManager.default.removeItem(at: destination) }
    let encodedMetadata = String(data: try dropboxJSON(dropboxMeta(physical, revision: rev, tagged: false)), encoding: .utf8)!
    DropboxFixtureProtocol.install { request in
        try verifyRequest(request)
        let args = try dropboxArgs(request)
        try dropboxRequire(args["path"] as? String == physical && request.url?.path == "/2/files/download", "Wrong content download path")
        if request.value(forHTTPHeaderField: "Range") == "bytes=1-2" {
            return (206, ["Dropbox-API-Result": encodedMetadata, "Content-Range": "bytes 1-2/3", "Content-Length": "2"], Data([2, 3]))
        }
        return (200, ["Dropbox-API-Result": encodedMetadata, "Content-Length": "3"], Data([1, 2, 3]))
    }
    let sdkRevision = try await client.downloadFile(path: path, to: destination, expectedETag: quoted) { _ in }
    let sdkDownloaded = try Data(contentsOf: destination)
    try dropboxRequire(sdkRevision == quoted && sdkDownloaded == Data([1, 2, 3]), "Official SDK streaming download receipt mismatch")
    let downloadRevision = try await client.downloadFile(path: path, to: destination, expectedETag: quoted, maximumBytes: 3) { _ in }
    let downloaded = try Data(contentsOf: destination)
    try dropboxRequire(downloadRevision == quoted && downloaded == Data([1, 2, 3]), "Bounded download did not verify payload and revision")
    let range = try await client.downloadRange(path: path, range: 1...2, expectedETag: quoted)
    try dropboxRequire(range == Data([2, 3]), "Range response not exact")
    do {
        _ = try await client.downloadFile(path: path, to: destination, expectedETag: "\"abcdef0123456789\"") { _ in }
        throw DropboxRegressionFailure(description: "Mismatched revision downloaded")
    } catch let error as StorageError {
        let preserved = try Data(contentsOf: destination)
        try dropboxRequire(error.isPreconditionFailure && preserved == downloaded, "Revision mismatch replaced prior data")
    }
    // SwiftyDropbox.cancel clears its callback; ensure a mid-flight SDK
    // request still terminates immediately via our continuation bridge.
    let started = DropboxFixtureSignal()
    DropboxFixtureProtocol.install { request in
        try verifyRequest(request)
        started.signal()
        Thread.sleep(forTimeInterval: 0.8)
        return (200, ok, try dropboxJSON(dropboxMeta(physical, revision: rev)))
    }
    let cancelledTask = Task { try await client.currentResource(path: path) }
    // Poll without blocking the SDK's main-queue response delivery.
    for _ in 0..<100 {
        if started.isSet { break }
        try await Task.sleep(nanoseconds: 10_000_000)
    }
    try dropboxRequire(started.isSet, "Cancellation fixture never received SDK request")
    let cancelStart = Date()
    cancelledTask.cancel()
    do {
        _ = try await cancelledTask.value
        throw DropboxRegressionFailure(description: "Canceled SDK request completed normally")
    } catch is CancellationError {
        try dropboxRequire(Date().timeIntervalSince(cancelStart) < 0.5, "SDK cancellation hung waiting for response")
    }
    try await Task.sleep(nanoseconds: 900_000_000)
    try await runDropboxManagedPrimitiveRegressionTests(fixture: fixture, session: session)
    print("✅ Dropbox storage API regression passed")
}

/// Stateful synthetic Dropbox namespace over the real SDK loopback receiver.
/// Every mutation records exact revisions/IDs; injected races happen inside
/// the receiving route, not just in the caller's preflight.
private final class DropboxManagedFixture: @unchecked Sendable {
    struct Node {
        var id: String
        var revision: String?
        var bytes: Data?
        var isFolder: Bool { bytes == nil }
    }
    enum Fault: Equatable {
        case none
        case createRace(String)
        case changeAtDelete(String)
        case loseUpload(String)
        case loseMove(String)
        case addChildAtMove(String)
    }
    private let lock = NSLock()
    private var nodes: [String: Node] = [:]
    private var counter: UInt64 = 0
    private var fault = Fault.none
    private var nonemptyDeletes = 0
    private var nativeFileMoves = 0

    func setFault(_ value: Fault) { lock.withLock { fault = value } }
    func node(_ path: String) -> Node? { lock.withLock { nodes[path] } }
    func stats() -> (Int, Int) { lock.withLock { (nonemptyDeletes, nativeFileMoves) } }
    func seedFolder(_ path: String) { lock.withLock { nodes[path] = makeNode(nil) } }
    func seedFile(_ path: String, bytes: Data) -> String {
        lock.withLock {
            let value = makeNode(bytes)
            nodes[path] = value
            return value.revision!
        }
    }
    private func makeNode(_ data: Data?) -> Node {
        counter += 1
        return Node(id: "id:fixture-\(counter)", revision: data == nil ? nil : String(format: "%016llx", counter), bytes: data)
    }
    private func foldedPath(_ value: String) -> String? {
        if value.hasPrefix("id:") { return nodes.first(where: { $0.value.id == value })?.key }
        return nodes.keys.first(where: { $0.lowercased() == value.lowercased() })
    }
    private func parent(_ path: String) -> String { (path as NSString).deletingLastPathComponent }
    private func parentExists(_ path: String) -> Bool {
        let p = parent(path)
        return p == "/" || nodes[p]?.isFolder == true
    }
    private func children(_ path: String) -> [String] {
        nodes.keys.filter { parent($0) == path }.sorted()
    }
    private func hash(_ data: Data) -> String {
        var aggregate = SHA256()
        for offset in stride(from: 0, to: data.count, by: 4 * 1024 * 1024) {
            aggregate.update(data: Data(SHA256.hash(data: data.subdata(in: offset..<min(data.count, offset + 4 * 1024 * 1024)))))
        }
        return aggregate.finalize().map { String(format: "%02x", $0) }.joined()
    }
    private func metadata(_ path: String, _ node: Node, tagged: Bool = true) -> [String: Any] {
        var result = dropboxMeta(path, revision: node.revision, length: node.bytes?.count ?? 0, tagged: tagged)
        result["id"] = node.id
        if let bytes = node.bytes { result["content_hash"] = hash(bytes) }
        return result
    }
    private let jsonHeaders = ["Content-Type": "application/json"]
    private func missing() throws -> (Int, [String: String], Data) {
        (409, jsonHeaders, try dropboxJSON(["error": [".tag": "path", "path": [".tag": "not_found"]]]))
    }
    private func conflict(_ route: String) throws -> (Int, [String: String], Data) {
        let write: [String: Any] = [".tag": "conflict", "conflict": [".tag": "file"]]
        let error: [String: Any]
        if route == "/2/files/upload" {
            error = [".tag": "path", "reason": write, "upload_session_id": "fixture-session"]
        } else if route == "/2/files/delete_v2" {
            error = [".tag": "path_write", "path_write": write]
        } else if route == "/2/files/move_v2" {
            error = [".tag": "to", "to": write]
        } else { error = [".tag": "path", "path": write] }
        return (409, jsonHeaders, try dropboxJSON(["error": error]))
    }
    private func ok(_ value: Any) throws -> (Int, [String: String], Data) {
        (200, jsonHeaders, try dropboxJSON(value))
    }
    func respond(_ request: URLRequest) throws -> (Int, [String: String], Data) {
        try lock.withLock {
            try dropboxRequire(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-only-token", "Managed fixture bearer missing")
            let route = request.url?.path ?? ""
            let args = try dropboxArgs(request)
            let path = args["path"] as? String ?? ""
            switch route {
            case "/2/files/get_metadata":
                guard let actual = foldedPath(path), let node = nodes[actual] else { return try missing() }
                return try ok(metadata(actual, node))
            case "/2/files/list_folder":
                let actual: String
                if path.isEmpty { actual = "/" }
                else {
                    guard let resolved = foldedPath(path), nodes[resolved]?.isFolder == true else { return try missing() }
                    actual = resolved
                }
                return try ok(["entries": children(actual).map { metadata($0, nodes[$0]!) }, "cursor": "done", "has_more": false])
            case "/2/files/create_folder_v2":
                try dropboxRequire(args["autorename"] as? Bool == false, "Folder create allowed autorename")
                if fault == .createRace(path) {
                    fault = .none; nodes[path] = makeNode(nil)
                    return try conflict(route)
                }
                guard foldedPath(path) == nil, parentExists(path) else { return try conflict(route) }
                let folder = makeNode(nil); nodes[path] = folder
                return try ok(["metadata": metadata(path, folder, tagged: false)])
            case "/2/files/upload":
                let mode = args["mode"] as? [String: String]
                try dropboxRequire(args["strict_conflict"] as? Bool == true && args["autorename"] as? Bool == false,
                                   "Managed upload lost strict conditions")
                let actual = foldedPath(path)
                switch mode?[".tag"] {
                case "add": if actual != nil { return try conflict(route) }
                case "update":
                    guard let actual, let node = nodes[actual], node.revision == mode?["update"] else { return try conflict(route) }
                default: throw DropboxRegressionFailure(description: "Managed fixture received unconditional upload")
                }
                guard parentExists(path), let bytes = request.httpBody else {
                    throw DropboxRegressionFailure(description: "Managed fixture upload body unavailable")
                }
                let result = makeNode(bytes); nodes[path] = result
                if fault == .loseUpload(path) { fault = .none; return (503, jsonHeaders, Data()) }
                return try ok(metadata(path, result, tagged: false))
            case "/2/files/download":
                guard let actual = foldedPath(path), let node = nodes[actual], let bytes = node.bytes else { return try missing() }
                let header = String(data: try dropboxJSON(metadata(actual, node, tagged: false)), encoding: .utf8)!
                return (200, ["Dropbox-API-Result": header, "Content-Length": String(bytes.count)], bytes)
            case "/2/files/delete_v2":
                guard let actual = foldedPath(path), var value = nodes[actual] else { return try missing() }
                if fault == .changeAtDelete(actual) {
                    fault = .none
                    // Simulate an external writer after the caller has checked
                    // its original accepted revision but before parent_rev.
                    value = makeNode(Data([99]))
                    nodes[actual] = value
                }
                if value.isFolder {
                    if !children(actual).isEmpty {
                        nonemptyDeletes += 1
                        throw DropboxRegressionFailure(description: "Recursive delete dispatch on occupied folder")
                    }
                    try dropboxRequire(path.hasPrefix("id:"), "Folder deletion not pinned to stable ID")
                } else {
                    guard args["parent_rev"] as? String == value.revision else { return try conflict(route) }
                }
                nodes.removeValue(forKey: actual)
                return try ok(["metadata": metadata(actual, value)])
            case "/2/files/move_v2":
                guard let from = args["from_path"] as? String, let to = args["to_path"] as? String,
                      let actual = foldedPath(from), let node = nodes[actual], foldedPath(to) == nil,
                      parentExists(to) else { return try conflict(route) }
                try dropboxRequire(args["autorename"] as? Bool == false, "Folder move lost exclusive destination")
                if !node.isFolder { nativeFileMoves += 1; throw DropboxRegressionFailure(description: "Managed file used unversioned native move") }
                try dropboxRequire(from.hasPrefix("id:"), "Cleanup relocation not pinned to folder identity")
                if fault == .addChildAtMove(actual) {
                    fault = .none; nodes[actual + "/unexpected"] = makeNode(Data([42]))
                }
                let snapshot = nodes.filter { $0.key == actual || $0.key.hasPrefix(actual + "/") }
                for (key, value) in snapshot {
                    nodes.removeValue(forKey: key)
                    nodes[to + String(key.dropFirst(actual.count))] = value
                }
                if fault == .loseMove(to) { fault = .none; return (503, jsonHeaders, Data()) }
                return try ok(["metadata": metadata(to, node)])
            default: throw DropboxRegressionFailure(description: "Unexpected managed route: \(route)")
            }
        }
    }
}

private func runDropboxManagedPrimitiveRegressionTests(fixture: DropboxLoopbackFixture, session: URLSession) async throws {
    let state = DropboxManagedFixture()
    state.seedFolder("/Vault")
    state.seedFolder("/Vault/d")
    let client = DropboxStorageClient.isolatedRegressionClient(port: fixture.port, session: session, cooperatingNamespace: true)
    DropboxFixtureProtocol.install { request in try state.respond(request) }
    try dropboxRequire(client.supportsManagedFileMovePhases && client.supportsSourceScopedDirectoryMovePlan &&
                       client.requiresVerifiedDirectoryDeleteAdmission && !client.supportsProductionVaultTrash &&
                       !client.capabilities.supportsServerSideMove, "Managed qualification flags incorrect")

    let folder = "/Vault/d/exclusive.c9r"
    state.setFault(.createRace(folder))
    do {
        try await client.createManagedMoveWrapperIfAbsent(path: folder)
        throw DropboxRegressionFailure(description: "Concurrent folder reservation wrongly adopted")
    } catch let error as StorageError { try dropboxRequire(error.isPreconditionFailure, "Exclusive mkdir did not report conflict") }
    try dropboxRequire(state.node(folder)?.isFolder == true, "Concurrent folder was overwritten")
    try await client.createManagedMoveWrapperIfAbsent(path: "/Vault/d/new.c9r")

    let source = "/Vault/d/source.c9r", target = "/Vault/d/target.c9r"
    let sourceBytes = Data([1, 2, 3, 4])
    let revision = state.seedFile(source, bytes: sourceBytes)
    let moved = try await client.moveWithRevision(from: source, to: target, expectedETag: "\"\(revision)\"")
    try dropboxRequire(state.node(source) == nil && state.node(target)?.bytes == sourceBytes &&
                       moved == "\"\(state.node(target)!.revision!)\"", "Pinned copy/delete migration did not commit exactly")
    let copy = "/Vault/d/copy.c9r"
    let copied = try await client.copyVerifiedSource(from: target, to: copy, sourceETag: moved)
    try dropboxRequire(state.node(copy)?.bytes == sourceBytes && state.node(target)?.bytes == sourceBytes &&
                       copied == "\"\(state.node(copy)!.revision!)\"", "Pinned copy failed or removed source")

    let alias = "/Vault/d/CASE.c9r"
    _ = state.seedFile(alias, bytes: Data([9]))
    do {
        _ = try await client.copyVerifiedSource(from: target, to: "/Vault/d/case.c9r", sourceETag: moved)
        throw DropboxRegressionFailure(description: "Case-fold collision accepted")
    } catch let error as StorageError { try dropboxRequire(error.isPreconditionFailure, "Case-fold alias not a conflict") }
    try dropboxRequire(state.node(alias)?.bytes == Data([9]) && state.node("/Vault/d/case.c9r") == nil,
                       "Exact existing encrypted name lost on case-fold collision")
    let empty = "/Vault/d/empty.c9r"
    state.seedFolder(empty)
    try await client.delete(path: empty)
    try dropboxRequire(state.node(empty) == nil, "Verified empty direct folder did not delete")

    let conflicted = "/Vault/d/changed.c9r", published = "/Vault/d/published.c9r"
    let stale = state.seedFile(conflicted, bytes: sourceBytes)
    state.setFault(.changeAtDelete(conflicted))
    do {
        _ = try await client.moveWithRevision(from: conflicted, to: published, expectedETag: "\"\(stale)\"")
        throw DropboxRegressionFailure(description: "Source version race silently deleted changed data")
    } catch StorageError.indeterminateMutation { }
    try dropboxRequire(state.node(conflicted)?.bytes == Data([99]) && state.node(published)?.bytes == sourceBytes,
                       "Partial migration did not preserve new source and committed target")

    let oldDir = "/Vault/d/old.c9r", newDir = "/Vault/d/new-directory.c9r"
    state.seedFolder(oldDir); state.seedFolder(newDir)
    let pointer = oldDir + "/dir.c9r", destination = newDir + "/dir.c9r"
    let pointerBytes = Data("00000000-1111-2222-3333-444444444444".utf8)
    let pointerRevision = state.seedFile(pointer, bytes: pointerBytes)
    let plan = "/.clouddrive-transactions/fixture/dir-move-" + String(repeating: "a", count: 64)
    try await client.prepareDirectoryPointerMove(from: pointer, to: destination, expectedETag: "\"\(pointerRevision)\"", transactionPath: plan)
    state.setFault(.loseUpload(destination))
    do {
        try await client.moveDirectoryPointer(from: pointer, to: destination, expectedETag: "\"\(pointerRevision)\"", transactionPath: plan)
        throw DropboxRegressionFailure(description: "Lost pointer commit response falsely accepted")
    } catch StorageError.indeterminateMutation { }
    try dropboxRequire(state.node(pointer)?.bytes == pointerBytes && state.node(destination)?.bytes == pointerBytes &&
                       state.node(plan) != nil, "Lost pointer response did not preserve both and plan")
    try await client.moveDirectoryPointer(from: pointer, to: destination, expectedETag: "\"\(pointerRevision)\"", transactionPath: plan)
    try await client.finishDirectoryPointerMove(from: pointer, to: destination, transactionPath: plan)
    try dropboxRequire(state.node(pointer) == nil && state.node(destination)?.bytes == pointerBytes && state.node(plan) == nil,
                       "Pointer move recovery did not retire exact source/plan")

    let stageBase = "/.clouddrive-transactions/fixture/"
    let wrapper = "/Vault/d/wrapper.c9s", stage = stageBase + "short-delete-" + String(repeating: "b", count: 64)
    state.seedFolder(wrapper)
    state.setFault(.loseMove(stage))
    do {
        try await client.removeEmptyDirectory(path: wrapper, stagingPath: stage)
        throw DropboxRegressionFailure(description: "Lost quarantine response falsely accepted")
    } catch let error as StorageError { try dropboxRequire(error.statusCode == 503 || error.statusCode == nil, "Unexpected quarantine error") }
    try dropboxRequire(state.node(wrapper) == nil && state.node(stage)?.isFolder == true &&
                       state.node(stage + ".dropbox-owner") != nil, "Ownership witness absent after lost quarantine response")
    try await client.removeEmptyDirectory(path: wrapper, stagingPath: stage)
    let cleared = try await client.isExternalCleanupStageClear(path: stage, knownUnusedByAcceptedDriver: false)
    try dropboxRequire(state.node(stage) == nil && state.node(stage + ".dropbox-owner") == nil && cleared,
                       "Quarantine recovery did not clean proven stage and marker")

    let racedWrapper = "/Vault/d/raced.c9s", racedStage = stageBase + "short-delete-" + String(repeating: "c", count: 64)
    state.seedFolder(racedWrapper)
    state.setFault(.addChildAtMove(racedWrapper))
    do {
        try await client.removeEmptyDirectory(path: racedWrapper, stagingPath: racedStage)
        throw DropboxRegressionFailure(description: "Unknown child during quarantine was deleted")
    } catch StorageError.indeterminateMutation { }
    try dropboxRequire(state.node(racedWrapper + "/unexpected")?.bytes == Data([42]) && state.node(racedStage) == nil,
                       "Unknown child not restored safely to original folder")
    do {
        try await client.delete(path: racedWrapper)
        throw DropboxRegressionFailure(description: "Direct folder deletion erased unknown child")
    } catch StorageError.indeterminateMutation { }

    let unknown = stageBase + "short-delete-" + String(repeating: "d", count: 64)
    state.seedFolder(unknown)
    do {
        try await client.removeEmptyDirectory(path: "/Vault/d/nonexistent.c9s", stagingPath: unknown)
        throw DropboxRegressionFailure(description: "Unknown external stage wrongly adopted")
    } catch StorageError.indeterminateMutation { }
    let stats = state.stats()
    try dropboxRequire(state.node(unknown)?.isFolder == true && stats.0 == 0 && stats.1 == 0,
                       "Unsafe folder recursion or unversioned native move was dispatched")
    print("✅ Dropbox managed primitives: exclusive mkdir, pinned copy/delete, plan recovery, quarantine recovery, concurrent-child preservation")
}
