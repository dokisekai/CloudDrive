import Foundation
import CryptoKit
import CloudDriveContracts
#if !GOOGLE_DRIVE_STANDALONE_TEST
@testable import CloudDriveStorage
#endif

private final class GoogleDriveFixtureProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private static var handler: ((URLRequest) throws -> (Int,Data,[String:String]))?
    static func configure(_ handler: @escaping (URLRequest) throws -> (Int,Data)) {
        configureResponse { request in let (status, data) = try handler(request); return (status,data,["Content-Type":"application/json"]) }
    }
    static func configureResponse(rootStatus: Int = 200, _ handler: @escaping (URLRequest) throws -> (Int,Data,[String:String])) {
        lock.withLock {
            self.handler = { request in
                if request.httpMethod == "GET", request.url?.path == "/drive/v3/files/folder_id" {
                    guard request.value(forHTTPHeaderField:"Authorization") == "Bearer synthetic-fixture" else { throw StorageError.invalidOperation }
                    if rootStatus != 200 { return (rootStatus,try googleDriveJSON(["error":["code":rootStatus,"message":"synthetic"]]),["Content-Type":"application/json"]) }
                    var root = googleDriveItem("folder_id","Renamed root",folder:true); root["parents"] = ["my_drive"]
                    return (200,try googleDriveJSON(root),["Content-Type":"application/json"])
                }
                return try handler(request)
            }
        }
    }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            guard let handler = Self.lock.withLock({ Self.handler }), let url = request.url else { throw StorageError.invalidOperation }
            let (code, bytes, headers) = try handler(request)
            guard let response = HTTPURLResponse(url:url,statusCode:code,httpVersion:"HTTP/1.1",headerFields:headers) else { throw StorageError.invalidOperation }
            client?.urlProtocol(self,didReceive:response,cacheStoragePolicy:.notAllowed)
            client?.urlProtocol(self,didLoad:bytes)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self,didFailWithError:error) }
    }
    override func stopLoading() {}
}
private func googleDriveJSON(_ value: [String:Any]) throws -> Data { try JSONSerialization.data(withJSONObject:value.merging(["kind":"drive#fileList"]) { old, _ in old }) }
private func googleDriveItem(_ id: String, _ name: String, folder: Bool = false) -> [String:Any] {
    var item: [String:Any] = ["kind":"drive#file","id":id,"name":name,"mimeType":folder ? "application/vnd.google-apps.folder" : "application/octet-stream","parents":["folder_id"],"trashed":false]
    if !folder { item["size"] = "17" }
    return item
}
private func googleDriveExpectedUnsupported(_ block: () async throws -> Void) async throws {
    do { try await block(); throw StorageError.invalidOperation }
    catch StorageError.notSupported { }
}

/// Mock endpoint verifies strict path selection, multi-page namespace checks, and fail-closed contract.
/// Actual Google Drive qualification requires a real authorized isolated test folder.
func runGoogleDriveRegression() async throws {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [GoogleDriveFixtureProtocol.self]
    let session = URLSession(configuration:configuration)
    defer { session.invalidateAndCancel() }
    let driver = GoogleDriveStorageClient(accessToken:{"synthetic-fixture"},rootID:"folder_id",session:session)
    guard !driver.supportsProductionVaultTrash, !driver.capabilities.supportsRandomAccessDownload,
          !driver.capabilities.supportsServerSideCopy, !driver.capabilities.supportsServerSideMove else { throw StorageError.invalidOperation }
    GoogleDriveFixtureProtocol.configure { _ in throw StorageError.invalidOperation }
    try await googleDriveExpectedUnsupported { _ = try await driver.uploadFile(localURL:URL(fileURLWithPath:"/unused"),to:"/a",mode:.createIfAbsent,progress:{_ in}) }
    try await googleDriveExpectedUnsupported { _ = try await driver.uploadFile(localURL:URL(fileURLWithPath:"/unused"),to:"/a",mode:.replace(expectedETag:"\"old\""),progress:{_ in}) }
    try await googleDriveExpectedUnsupported { try await driver.delete(path:"/a",expectedETag:"\"old\"") }
    try await googleDriveExpectedUnsupported { try await driver.move(from:"/a",to:"/b",expectedETag:"\"old\"") }
    try await googleDriveExpectedUnsupported { _ = try await driver.downloadRange(path:"/a",range:0...8,expectedETag:"\"old\"") }
    try await googleDriveExpectedUnsupported { _ = try await driver.downloadFile(path:"/a",to:URL(fileURLWithPath:"/unused"),expectedETag:"\"old\"",progress:{_ in}) }
    try await googleDriveExpectedUnsupported { _ = try await driver.listDirectoryPhysicalMetadata(path:"/") }
    GoogleDriveFixtureProtocol.configure { request in
        guard request.httpMethod == "GET", request.url?.host == "www.googleapis.com",
              request.value(forHTTPHeaderField:"Authorization") == "Bearer synthetic-fixture",
              let url = request.url, let components = URLComponents(url:url,resolvingAgainstBaseURL:false) else { throw StorageError.invalidOperation }
        let query = Dictionary(uniqueKeysWithValues:(components.queryItems ?? []).map { ($0.name,$0.value ?? "") })
        guard query["q"] == "'folder_id' in parents and trashed = false", query["spaces"] == "drive" else { throw StorageError.invalidOperation }
        if query["pageToken"] == nil { return (200,try googleDriveJSON(["files":[googleDriveItem("id1","visible.txt")],"nextPageToken":"p2"])) }
        guard query["pageToken"] == "p2" else { throw StorageError.invalidOperation }
        return (200,try googleDriveJSON(["files":[googleDriveItem("id2","subfolder",folder:true)]]))
    }
    let resources = try await driver.listDirectory(path:"/")
    guard resources.map(\.path) == ["/visible.txt","/subfolder"], resources[0].contentLength == 17,
          resources[0].etag == nil, resources[1].isDirectory else { throw StorageError.invalidOperation }
    GoogleDriveFixtureProtocol.configure { request in
        guard let url = request.url, let components = URLComponents(url:url,resolvingAgainstBaseURL:false) else { throw StorageError.invalidOperation }
        let query = Dictionary(uniqueKeysWithValues:(components.queryItems ?? []).map { ($0.name,$0.value ?? "") })
        guard query["q"] == "'folder_id' in parents and trashed = false and name = 'a\\'b\\\\c'" else { throw StorageError.invalidOperation }
        if query["pageToken"] == nil { return (200,try googleDriveJSON(["files":[googleDriveItem("first","a'b\\c")],"nextPageToken":"p2"])) }
        return (200,try googleDriveJSON(["files":[googleDriveItem("second","a'b\\c")]]))
    }
    do { _ = try await driver.currentResource(path:"/a'b\\c"); throw StorageError.invalidOperation }
    catch StorageError.serverError(let status,_) where status == 409 { }
    GoogleDriveFixtureProtocol.configure { _ in (200,try googleDriveJSON(["files":[],"incompleteSearch":true])) }
    do { _ = try await driver.listDirectory(path:"/"); throw StorageError.invalidOperation }
    catch StorageError.networkError { }
    GoogleDriveFixtureProtocol.configure { _ in (200,try googleDriveJSON(["files":[],"nextPageToken":"repeat"])) }
    do { _ = try await driver.listDirectory(path:"/"); throw StorageError.invalidOperation }
    catch StorageError.networkError { }
    // Missing previously selected root (e.g. revoked drive.file access) must
    // never look like an empty namespace or missing child.
    GoogleDriveFixtureProtocol.configureResponse(rootStatus:404) { _ in throw StorageError.invalidOperation }
    do { _ = try await driver.currentResource(path:"/a"); throw StorageError.invalidOperation }
    catch StorageError.permissionDenied {}
    GoogleDriveFixtureProtocol.configure { request in
        guard request.url?.path == "/drive/v3/about" else { throw StorageError.invalidOperation }
        return (200,try googleDriveJSON(["kind":"drive#about","user":["permissionId":"stable-user-fixture"]]))
    }
    guard try await driver.accountIdentity() == "stable-user-fixture", driver.rootID == "folder_id" else { throw StorageError.invalidOperation }
    try await googleDriveSDKMutationRegression(driver)
    try await googleDriveOverwriteRegression(driver)
    try await googleDriveQualificationTrashRegression(session:session)
    try await googleDriveRawCopyRegression(driver)
    print("Google Drive official SDK driver: pagination, escaping, duplicate rejection, incomplete search rejection, conditional fail-closed, no production qualification PASS")
}


private final class GoogleDriveFixtureCounter: @unchecked Sendable {
    private let lock = NSLock(); private var count = 0
    func next() -> Int { lock.withLock { count += 1; return count } }
    var value: Int { lock.withLock { count } }
}

private func googleDriveSDKMutationRegression(_ driver: GoogleDriveStorageClient) async throws {
    // Exact file DELETE and MOVE remain raw, isolated qualification-only APIs.
    let counter = GoogleDriveFixtureCounter()
    GoogleDriveFixtureProtocol.configureResponse { request in
        guard request.url?.host == "www.googleapis.com", request.value(forHTTPHeaderField:"Authorization") == "Bearer synthetic-fixture" else { throw StorageError.invalidOperation }
        let step = counter.next(), path = request.url?.path
        switch step {
        case 1:
            guard request.httpMethod == "GET", path == "/drive/v3/files" else { throw StorageError.invalidOperation }
            return (200,try googleDriveJSON(["files":[googleDriveItem("file_to_delete","delete.txt")]]),["Content-Type":"application/json"])
        case 2:
            guard request.httpMethod == "DELETE", path == "/drive/v3/files/file_to_delete" else { throw StorageError.invalidOperation }
            return (204,Data(),[:])
        case 3:
            guard request.httpMethod == "GET", path == "/drive/v3/files" else { throw StorageError.invalidOperation }
            return (200,try googleDriveJSON(["files":[]]),["Content-Type":"application/json"])
        case 4,5,7,8:
            guard request.httpMethod == "GET", path == "/drive/v3/files" else { throw StorageError.invalidOperation }
            let rows: [[String:Any]] = step == 4 ? [googleDriveItem("file_moved","src.txt")] : step == 7 ? [googleDriveItem("file_moved","dst.txt")] : []
            return (200,try googleDriveJSON(["files":rows]),["Content-Type":"application/json"])
        case 6:
            guard request.httpMethod == "PATCH", path == "/drive/v3/files/file_moved" else { throw StorageError.invalidOperation }
            return (200,try googleDriveJSON(googleDriveItem("file_moved","dst.txt")),["Content-Type":"application/json"])
        default: throw StorageError.invalidOperation
        }
    }
    try await driver.delete(path:"/delete.txt")
    try await driver.move(from:"/src.txt",to:"/dst.txt")
    guard counter.value == 8 else { throw StorageError.invalidOperation }
    let folderRemoval = GoogleDriveFixtureCounter()
    GoogleDriveFixtureProtocol.configure { request in
        guard folderRemoval.next() == 1, request.httpMethod == "GET" else { throw StorageError.invalidOperation }
        return (200,try googleDriveJSON(["files":[googleDriveItem("folder_unknown_children","folder",folder:true)]]))
    }
    try await googleDriveExpectedUnsupported { try await driver.delete(path:"/folder") }
    try await googleDriveExpectedUnsupported { try await driver.removeEmptyDirectory(path:"/folder",stagingPath:"/staging") }
    guard folderRemoval.value == 1 else { throw StorageError.invalidOperation }

    let blob = FileManager.default.temporaryDirectory.appendingPathComponent("cd-google-sdk-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:blob) }
    try Data([0x5A]).write(to:blob)
    for outcome in [GoogleDriveCreationFixture.Outcome.success,.lostResponse,.conflict,.wrongMarker,.notVisible,.duplicate] {
        let fixture = GoogleDriveCreationFixture(folder:true,outcome:outcome)
        GoogleDriveFixtureProtocol.configureResponse(fixture.handle)
        if outcome == .success || outcome == .lostResponse || outcome == .conflict {
            try await driver.createDirectory(path:"/made")
        } else {
            do { try await driver.createDirectory(path:"/made"); throw StorageError.invalidOperation }
            catch StorageError.indeterminateMutation {}
        }
        guard fixture.generated == 1, fixture.created == 1, !fixture.unexpected else { throw StorageError.invalidOperation }
    }
    for outcome in [GoogleDriveCreationFixture.Outcome.success,.lostResponse,.conflict,.wrongDigest,.evilOrigin] {
        let fixture = GoogleDriveCreationFixture(folder:false,outcome:outcome)
        GoogleDriveFixtureProtocol.configureResponse(fixture.handle)
        if outcome == .success || outcome == .lostResponse || outcome == .conflict {
            guard try await driver.uploadFile(localURL:blob,to:"/made",mode:.forceOverwrite,progress:{_ in}) == nil else { throw StorageError.invalidOperation }
        } else {
            do { _ = try await driver.uploadFile(localURL:blob,to:"/made",mode:.forceOverwrite,progress:{_ in}); throw StorageError.invalidOperation }
            catch StorageError.indeterminateMutation {}
        }
        guard fixture.generated == 1, fixture.created == 1, !fixture.unexpected else { throw StorageError.invalidOperation }
    }
    let started = GoogleDriveFixtureCounter()
    GoogleDriveFixtureProtocol.configure { _ in
        _ = started.next(); Thread.sleep(forTimeInterval:0.35)
        return (200,try googleDriveJSON(["files":[]]))
    }
    let query = Task { try await driver.listDirectory(path:"/") }
    for _ in 0..<100 where started.value == 0 { try await Task.sleep(nanoseconds:10_000_000) }
    guard started.value == 1 else { query.cancel(); throw StorageError.invalidOperation }
    query.cancel()
    do { _ = try await query.value; throw StorageError.invalidOperation }
    catch is CancellationError {}
    print("Google Drive SDK generated-ID recovery: exact marker, parent, SHA256, duplicate detection, no blind retries, root scope loss and directory removal fail closed PASS")
}

private final class GoogleDriveCreationFixture: @unchecked Sendable {
    enum Outcome { case success, lostResponse, conflict, wrongMarker, notVisible, duplicate, wrongDigest, evilOrigin }
    private let lock = NSLock()
    let folder: Bool, outcome: Outcome
    private var record: [String:Any]?
    private var _generated = 0, _created = 0, _unexpected = false
    var generated: Int { lock.withLock { _generated } }
    var created: Int { lock.withLock { _created } }
    var unexpected: Bool { lock.withLock { _unexpected } }
    init(folder:Bool,outcome:Outcome) { self.folder=folder; self.outcome=outcome }
    private func json(_ object:[String:Any],status:Int=200) throws -> (Int,Data,[String:String]) { (status,try googleDriveJSON(object),["Content-Type":"application/json"]) }
    private func body(_ request:URLRequest) throws -> [String:Any] {
        var bytes = request.httpBody ?? Data()
        if bytes.isEmpty, let stream = request.httpBodyStream {
            stream.open(); defer { stream.close() }
            var buffer = [UInt8](repeating:0,count:4096)
            while bytes.count <= 65536 {
                let count = stream.read(&buffer,maxLength:buffer.count)
                guard count >= 0 else { throw StorageError.invalidOperation }
                if count == 0 { break }; bytes.append(contentsOf:buffer.prefix(count))
            }
        }
        guard bytes.count <= 65536, let json = try JSONSerialization.jsonObject(with:bytes) as? [String:Any] else { throw StorageError.invalidOperation }
        return json
    }
    func handle(_ request:URLRequest) throws -> (Int,Data,[String:String]) {
        try lock.withLock {
            do {
                guard let url=request.url, url.host=="www.googleapis.com" else { throw StorageError.invalidOperation }
                let path=url.path, method=request.httpMethod
                if method == "GET", path == "/drive/v3/files/generateIds" {
                    _generated += 1
                    guard request.value(forHTTPHeaderField:"Authorization") == "Bearer synthetic-fixture" else { throw StorageError.invalidOperation }
                    return try json(["kind":"drive#generatedIds","ids":["reserved_fixture"],"space":"drive"])
                }
                if method == "GET", path == "/drive/v3/files/reserved_fixture" {
                    guard let record, outcome != .notVisible else { return try json(["error":["code":404]],status:404) }
                    return try json(record)
                }
                if method == "GET", path == "/drive/v3/files" {
                    var items = record.map { [$0] } ?? []
                    if outcome == .duplicate, record != nil { items.append(googleDriveItem("other_id","made",folder:folder)) }
                    return try json(["files":items])
                }
                if method == "POST", path.hasSuffix("/drive/v3/files") {
                    _created += 1
                    let metadata=try body(request)
                    guard metadata["id"] as? String == "reserved_fixture", metadata["name"] as? String == "made",
                          metadata["parents"] as? [String] == ["folder_id"],
                          let app = metadata["appProperties"] as? [String:String], let marker=app["clouddriveCreateIntent"], !marker.isEmpty else { throw StorageError.invalidOperation }
                    var created=googleDriveItem("reserved_fixture","made",folder:folder)
                    created["appProperties"] = ["clouddriveCreateIntent":outcome == .wrongMarker ? "foreign" : marker]
                    if !folder {
                        created["size"]="1"; created["sha256Checksum"] = outcome == .wrongDigest ? String(repeating:"0",count:64) : SHA256.hash(data:Data([0x5A])).map{String(format:"%02x",$0)}.joined()
                    }
                    if outcome != .evilOrigin { record=created }
                    if folder {
                        if outcome == .lostResponse { return try json(["error":["code":503]],status:503) }
                        if outcome == .conflict { return try json(["error":["code":409]],status:409) }
                        return try json(created)
                    }
                    guard request.value(forHTTPHeaderField:"X-Goog-Upload-Command") == "start" else { throw StorageError.invalidOperation }
                    return (200,Data(),["X-Goog-Upload-Status":"active","X-Goog-Upload-URL":outcome == .evilOrigin ? "https://example.invalid/forbidden-upload" : "https://www.googleapis.com/upload-session-fixture"])
                }
                if method == "PUT", path=="/upload-session-fixture", let record {
                    guard request.value(forHTTPHeaderField:"X-Goog-Upload-Command")?.contains("finalize") == true else { throw StorageError.invalidOperation }
                    if outcome == .lostResponse { return try json(["error":["code":503]],status:503) }
                    if outcome == .conflict { return try json(["error":["code":409]],status:409) }
                    return (200,try googleDriveJSON(record),["X-Goog-Upload-Status":"final","Content-Type":"application/json"])
                }
                throw StorageError.invalidOperation
            } catch { _unexpected=true; throw error }
        }
    }
}


private func googleDriveRequestBody(_ request: URLRequest, limit: Int) throws -> Data {
    var bytes = request.httpBody ?? Data()
    if bytes.isEmpty, let stream = request.httpBodyStream {
        stream.open(); defer { stream.close() }
        var buffer = [UInt8](repeating:0,count:4096)
        while bytes.count <= limit {
            let count = stream.read(&buffer,maxLength:buffer.count)
            guard count >= 0 else { throw StorageError.invalidOperation }
            if count == 0 { break }; bytes.append(contentsOf:buffer.prefix(count))
        }
    }
    guard bytes.count <= limit else { throw StorageError.invalidOperation }
    return bytes
}

/// Regression for live Google HTTP 400 while updating an existing small file.
/// Assert the official SDK generates documented media-only PATCH, not its
/// resumable endpoint or a metadata rename/parent update, and never accepts
/// a size-only or wrong SHA-256 receipt.
private func googleDriveOverwriteRegression(_ driver: GoogleDriveStorageClient) async throws {
    let local = FileManager.default.temporaryDirectory.appendingPathComponent("cd-google-overwrite-"+UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:local) }
    for bytes in [Data(), Data((0..<7681).map { UInt8(truncatingIfNeeded:$0 &* 29 &+ 3) })] {
        try bytes.write(to:local)
        for digestMismatch in [false,true] {
            let counter = GoogleDriveFixtureCounter()
            let old = googleDriveItem("existing_id","overwrite.bin")
            var updated = old; updated["size"] = String(bytes.count)
            updated["sha256Checksum"] = digestMismatch ? String(repeating:"0",count:64) : SHA256.hash(data:bytes).map{String(format:"%02x",$0)}.joined()
            let receipt = updated
            GoogleDriveFixtureProtocol.configureResponse { request in
                let step = counter.next(), path = request.url?.path
                guard request.url?.host == "www.googleapis.com", request.value(forHTTPHeaderField:"Authorization") == "Bearer synthetic-fixture" else { throw StorageError.invalidOperation }
                switch step {
                case 1:
                    guard request.httpMethod == "GET", path == "/drive/v3/files" else { throw StorageError.invalidOperation }
                    return (200,try googleDriveJSON(["files":[old]]),["Content-Type":"application/json"])
                case 2:
                    let params = URLComponents(url:request.url!,resolvingAgainstBaseURL:false)?.queryItems ?? []
                    guard request.httpMethod == "PATCH", path == "/upload/drive/v3/files/existing_id",
                          params.contains(where:{ $0.name == "uploadType" && $0.value == "media" }),
                          request.value(forHTTPHeaderField:"Content-Type") == "application/octet-stream",
                          request.value(forHTTPHeaderField:"X-Goog-Upload-Command") == nil,
                          try googleDriveRequestBody(request,limit:8192) == bytes else { throw StorageError.invalidOperation }
                    return (200,try googleDriveJSON(receipt),["Content-Type":"application/json"])
                case 3:
                    guard request.httpMethod == "GET", path == "/drive/v3/files/existing_id" else { throw StorageError.invalidOperation }
                    return (200,try googleDriveJSON(receipt),["Content-Type":"application/json"])
                case 4:
                    guard !digestMismatch, request.httpMethod == "GET", path == "/drive/v3/files" else { throw StorageError.invalidOperation }
                    return (200,try googleDriveJSON(["files":[receipt]]),["Content-Type":"application/json"])
                default: throw StorageError.invalidOperation
                }
            }
            if digestMismatch {
                do { _ = try await driver.uploadFile(localURL:local,to:"/overwrite.bin",mode:.forceOverwrite,progress:{_ in}); throw StorageError.invalidOperation }
                catch StorageError.indeterminateMutation {}
                guard counter.value == 3 else { throw StorageError.invalidOperation }
            } else {
                guard try await driver.uploadFile(localURL:local,to:"/overwrite.bin",mode:.forceOverwrite,progress:{_ in}) == nil, counter.value == 4 else { throw StorageError.invalidOperation }
            }
        }
    }
    // Larger updates retain file-backed SDK resumable transfer rather than
    // buffering the whole object in memory. Verify metadata is not rewritten.
    let large = Data(repeating:0x41,count:4*1024*1024+1); try large.write(to:local)
    let counter = GoogleDriveFixtureCounter(), old = googleDriveItem("existing_id","overwrite.bin")
    var updated = old; updated["size"] = String(large.count); updated["sha256Checksum"] = SHA256.hash(data:large).map{String(format:"%02x",$0)}.joined()
    let receipt = updated
    GoogleDriveFixtureProtocol.configureResponse { request in
        let step = counter.next(), path = request.url?.path
        switch step {
        case 1:
            guard request.httpMethod == "GET", path == "/drive/v3/files" else { throw StorageError.invalidOperation }
            return (200,try googleDriveJSON(["files":[old]]),["Content-Type":"application/json"])
        case 2:
            guard request.httpMethod == "PATCH", path == "/resumable/upload/drive/v3/files/existing_id",
                  request.value(forHTTPHeaderField:"X-Goog-Upload-Command") == "start" else { throw StorageError.invalidOperation }
            let bytes = try googleDriveRequestBody(request,limit:65536)
            if !bytes.isEmpty { guard let object = try JSONSerialization.jsonObject(with:bytes) as? [String:Any], object.isEmpty else { throw StorageError.invalidOperation } }
            return (200,Data(),["X-Goog-Upload-Status":"active","X-Goog-Upload-URL":"https://www.googleapis.com/upload-existing-fixture"])
        case 3:
            guard request.httpMethod == "PUT", path == "/upload-existing-fixture", request.value(forHTTPHeaderField:"X-Goog-Upload-Command")?.contains("finalize") == true else { throw StorageError.invalidOperation }
            return (200,try googleDriveJSON(receipt),["X-Goog-Upload-Status":"final","Content-Type":"application/json"])
        case 4:
            guard request.httpMethod == "GET", path == "/drive/v3/files/existing_id" else { throw StorageError.invalidOperation }
            return (200,try googleDriveJSON(receipt),["Content-Type":"application/json"])
        case 5:
            guard request.httpMethod == "GET", path == "/drive/v3/files" else { throw StorageError.invalidOperation }
            return (200,try googleDriveJSON(["files":[receipt]]),["Content-Type":"application/json"])
        default: throw StorageError.invalidOperation
        }
    }
    guard try await driver.uploadFile(localURL:local,to:"/overwrite.bin",mode:.forceOverwrite,progress:{_ in}) == nil, counter.value == 5 else { throw StorageError.invalidOperation }
    print("Google Drive SDK overwrite: actual media-only PATCH 0/7681 bytes, large file-backed resumable PATCH, exact existing ID+SHA256 PASS")
}


/// Drive Trash is not conditional delete; prove the helper's strict per-run
/// synthetic ownership, exact file pre/post identity, and reversible PATCH.
private func googleDriveQualificationTrashRegression(session:URLSession) async throws {
    let name = "CD-OAuth-QA-12345678-1234-1234-1234-123456789abc"
    let expected = Data([0x41,0x42,0x43,0x44])
    for outcome in [GoogleDriveTrashFixture.Outcome.success,.lostReply,.changedAfterPatch] {
        let fixture = GoogleDriveTrashFixture(expected:expected,outcome:outcome)
        GoogleDriveFixtureProtocol.configureResponse(fixture.handle)
        let driver = GoogleDriveStorageClient(accessToken:{"synthetic-fixture"},session:session)
        let root = "/"+name
        let payload = FileManager.default.temporaryDirectory.appendingPathComponent("cd-google-trash-"+UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:payload) }
        try expected.write(to:payload)
        try await driver.createDirectory(path:root+"/from")
        try await driver.createDirectory(path:root+"/to")
        _ = try await driver.uploadFile(localURL:payload,to:root+"/from/blob",mode:.forceOverwrite,progress:{_ in})
        try await driver.move(from:root+"/from/blob",to:root+"/to/moved")
        // Renaming and moving a tracked item preserve its known ID+marker;
        // another instance with no creation ledger cannot trash the same path.
        let other = GoogleDriveStorageClient(accessToken:{"synthetic-fixture"},session:session)
        do { try await other.trashQualificationFixtureFile(rootName:name,relativePath:"to/moved",expectedContents:expected); throw StorageError.invalidOperation }
        catch StorageError.permissionDenied {}
        do { try await driver.trashQualificationFixtureFile(rootName:"not-a-qa-root",relativePath:"to/moved",expectedContents:expected); throw StorageError.invalidOperation }
        catch StorageError.permissionDenied {}
        do { try await driver.trashQualificationFixtureFile(rootName:name,relativePath:"to/moved",expectedContents:Data([0x55])); throw StorageError.invalidOperation }
        catch StorageError.permissionDenied {}
        do { try await driver.trashQualificationFixtureFile(rootName:name,relativePath:"to",expectedContents:Data()); throw StorageError.invalidOperation }
        catch StorageError.permissionDenied {}
        guard fixture.trashCount == 0, !fixture.unexpected else { throw StorageError.invalidOperation }
        if outcome == .changedAfterPatch {
            do { try await driver.trashQualificationFixtureFile(rootName:name,relativePath:"to/moved",expectedContents:expected); throw StorageError.invalidOperation }
            catch StorageError.indeterminateMutation {}
        } else {
            try await driver.trashQualificationFixtureFile(rootName:name,relativePath:"to/moved",expectedContents:expected)
        }
        guard fixture.trashCount == 1, fixture.isRecoverablyTrashed, !fixture.unexpected else { throw StorageError.invalidOperation }
    }
    print("Google Drive qualification-only Trash: same-instance generated-ID ownership; wrong scope/content/folder refused; PATCH trashed=true confirmed by exact ID; lost response recovered; changed content indeterminate PASS")
}

private final class GoogleDriveTrashFixture: @unchecked Sendable {
    enum Outcome { case success,lostReply,changedAfterPatch }
    let expected:Data, outcome:Outcome
    private let lock = NSLock()
    private var rows:[String:[String:Any]]=[:]
    private var nextID=0, _trashCount=0, _unexpected=false
    private var uploadID:String?
    var trashCount:Int { lock.withLock { _trashCount } }
    var unexpected:Bool { lock.withLock { _unexpected } }
    var isRecoverablyTrashed:Bool { lock.withLock { rows.values.contains { ($0["trashed"] as? Bool)==true && ($0["name"] as? String)=="moved" } } }
    init(expected:Data,outcome:Outcome){self.expected=expected;self.outcome=outcome}
    private func json(_ value:[String:Any], status:Int=200)throws->(Int,Data,[String:String]){(status,try googleDriveJSON(value),["Content-Type":"application/json"])}
    private func body(_ request:URLRequest)throws->[String:Any]{
        let bytes=try googleDriveRequestBody(request,limit:65536)
        guard let object=try JSONSerialization.jsonObject(with:bytes) as? [String:Any] else { throw StorageError.invalidOperation }
        return object
    }
    func handle(_ request:URLRequest)throws->(Int,Data,[String:String]){
        try lock.withLock {
            do {
                guard let url=request.url,url.host=="www.googleapis.com" else { throw StorageError.invalidOperation }
                let path=url.path, method=request.httpMethod
                let params=Dictionary(uniqueKeysWithValues:(URLComponents(url:url,resolvingAgainstBaseURL:false)?.queryItems ?? []).map{($0.name,$0.value ?? "")})
                if method=="GET",path=="/drive/v3/files/generateIds" {
                    nextID += 1; return try json(["kind":"drive#generatedIds","ids":["generated_qa_\(nextID)"],"space":"drive"])
                }
                if method=="GET",path=="/drive/v3/files" {
                    guard let q=params["q"] else { throw StorageError.invalidOperation }
                    let matching=rows.values.filter { row in
                        guard (row["trashed"] as? Bool)==false, let parent=(row["parents"] as? [String])?.first, let name=row["name"] as? String else{return false}
                        let pathParent=parent=="my_drive" ? "root" : parent
                        let filter="'\(pathParent)' in parents and trashed = false"
                        return q==filter || q==filter+" and name = '\(name)'"
                    }
                    return try json(["files":Array(matching)])
                }
                if method=="POST",path.hasSuffix("/drive/v3/files") {
                    let metadata=try body(request)
                    guard let id=metadata["id"] as? String,rows[id]==nil,let name=metadata["name"] as? String,
                          let parent=(metadata["parents"] as? [String])?.first,let mime=metadata["mimeType"] as? String,
                          let app=metadata["appProperties"] as? [String:String],app["clouddriveCreateIntent"] != nil else{throw StorageError.invalidOperation}
                    let folder=mime=="application/vnd.google-apps.folder"
                    var row=googleDriveItem(id,name,folder:folder);row["parents"]=[parent=="root" ? "my_drive" : parent];row["appProperties"]=app
                    if !folder { row["size"]=String(expected.count);row["sha256Checksum"]=SHA256.hash(data:expected).map{String(format:"%02x",$0)}.joined() }
                    rows[id]=row
                    if folder { return try json(row) }
                    uploadID=id
                    return (200,Data(),["X-Goog-Upload-Status":"active","X-Goog-Upload-URL":"https://www.googleapis.com/qualification-upload"])
                }
                if method=="PUT",path=="/qualification-upload",let uploadID,let row=rows[uploadID] {
                    return (200,try googleDriveJSON(row),["Content-Type":"application/json","X-Goog-Upload-Status":"final"])
                }
                if path.hasPrefix("/drive/v3/files/"),let id=path.split(separator:"/").last.map(String.init),var row=rows[id] {
                    if method=="GET" {return try json(row)}
                    if method=="PATCH" {
                        let metadata=try body(request)
                        if metadata["trashed"] as? Bool == true {
                            guard metadata.count==1, row["name"] as? String=="moved",row["mimeType"] as? String=="application/octet-stream",
                                  params["addParents"]==nil,params["removeParents"]==nil else{throw StorageError.invalidOperation}
                            _trashCount += 1;row["trashed"]=true
                            if outcome == .changedAfterPatch { row["sha256Checksum"]=String(repeating:"0",count:64) }
                            rows[id]=row
                            if outcome == .lostReply { return try json(["error":["code":503]],status:503) }
                            return try json(row)
                        }
                        if let name=metadata["name"] as? String {
                            row["name"]=name
                            if let parent=params["addParents"] { row["parents"]=[parent] }
                            rows[id]=row; return try json(row)
                        }
                    }
                }
                throw StorageError.invalidOperation
            }catch{_unexpected=true;throw error}
        }
    }
}


private func googleDriveRawCopyRegression(_ driver:GoogleDriveStorageClient) async throws {
    guard !driver.capabilities.supportsServerSideCopy, !driver.supportsProductionVaultTrash else { throw StorageError.invalidOperation }
    let denied=GoogleDriveFixtureCounter()
    GoogleDriveFixtureProtocol.configure { _ in _=denied.next(); throw StorageError.invalidOperation }
    try await googleDriveExpectedUnsupported { _=try await driver.copy(from:"/src",to:"/dst",expectedETag:nil) }
    try await googleDriveExpectedUnsupported { _=try await driver.copyVerifiedSource(from:"/src",to:"/dst",sourceETag:"old") }
    guard denied.value==0 else { throw StorageError.invalidOperation }
    for outcome in [GoogleDriveCopyFixture.Outcome.success,.lostReceipt,.wrongReceiptID,.wrongDigest,.duplicateAfter,.targetExists,.folderSource,.sourceChanged] {
        let fixture=GoogleDriveCopyFixture(outcome:outcome)
        GoogleDriveFixtureProtocol.configureResponse(fixture.handle)
        switch outcome {
        case .success,.lostReceipt:
            try await driver.copy(from:"/src",to:"/dst")
            guard fixture.copyCount==1 else { throw StorageError.invalidOperation }
        case .targetExists:
            do { try await driver.copy(from:"/src",to:"/dst"); throw StorageError.invalidOperation }
            catch StorageError.serverError(let code,_) where code==409 {}
            guard fixture.copyCount==0 else { throw StorageError.invalidOperation }
        case .folderSource,.sourceChanged:
            try await googleDriveExpectedUnsupported { try await driver.copy(from:"/src",to:"/dst") }
            guard fixture.copyCount==0 else { throw StorageError.invalidOperation }
        default:
            do { try await driver.copy(from:"/src",to:"/dst"); throw StorageError.invalidOperation }
            catch StorageError.indeterminateMutation {}
            guard fixture.copyCount==1 else { throw StorageError.invalidOperation }
        }
        guard !fixture.unexpected else { throw StorageError.invalidOperation }
    }
    print("Google Drive SDK raw file-only COPY: exact source ID and captured digest, prepared copy ID, metadata/body, lost receipt recovery, wrong receipt/digest/duplicate refusal, folder/exclusive/conditional refusal PASS")
}

private final class GoogleDriveCopyFixture: @unchecked Sendable {
    enum Outcome { case success,lostReceipt,wrongReceiptID,wrongDigest,duplicateAfter,targetExists,folderSource,sourceChanged }
    let outcome:Outcome
    private let lock=NSLock()
    private var record:[String:Any]?
    private var _copyCount=0,_unexpected=false
    var copyCount:Int { lock.withLock { _copyCount } }
    var unexpected:Bool { lock.withLock { _unexpected } }
    private let digest=String(repeating:"a",count:64)
    init(outcome:Outcome){self.outcome=outcome}
    private func json(_ value:[String:Any],status:Int=200)throws->(Int,Data,[String:String]){(status,try googleDriveJSON(value),["Content-Type":"application/json"])}
    private func source(direct:Bool)->[String:Any]{
        var row=googleDriveItem("src_id","src",folder:outcome == .folderSource)
        if outcome != .folderSource { row["mimeType"]="image/png";row["sha256Checksum"]=(outcome == .sourceChanged && direct) ? String(repeating:"b",count:64) : digest }
        return row
    }
    func handle(_ request:URLRequest)throws->(Int,Data,[String:String]){
        try lock.withLock {
            do{
                guard let url=request.url,url.host=="www.googleapis.com",request.value(forHTTPHeaderField:"Authorization")=="Bearer synthetic-fixture" else{throw StorageError.invalidOperation}
                let path=url.path,method=request.httpMethod
                let params=Dictionary(uniqueKeysWithValues:(URLComponents(url:url,resolvingAgainstBaseURL:false)?.queryItems ?? []).map{($0.name,$0.value ?? "")})
                if method=="GET",path=="/drive/v3/files" {
                    if params["q"]?.hasSuffix("name = 'src'")==true { return try json(["files":[source(direct:false)]]) }
                    guard params["q"]?.hasSuffix("name = 'dst'")==true else {throw StorageError.invalidOperation}
                    if outcome == .targetExists {return try json(["files":[googleDriveItem("prior_id","dst")]])}
                    if let record {
                        let items=outcome == .duplicateAfter ? [record,googleDriveItem("other_id","dst")] : [record]
                        return try json(["files":items])
                    }
                    return try json(["files":[]])
                }
                if method=="GET",path=="/drive/v3/files/src_id" {return try json(source(direct:true))}
                if method=="GET",path=="/drive/v3/files/generateIds" {return try json(["kind":"drive#generatedIds","ids":["new_copy_id"],"space":"drive"])}
                if method=="POST",path=="/drive/v3/files/src_id/copy" {
                    _copyCount += 1
                    let body=try googleDriveRequestBody(request,limit:65536)
                    guard let metadata=try JSONSerialization.jsonObject(with:body) as? [String:Any], metadata["id"] as? String=="new_copy_id",
                          metadata["name"] as? String=="dst",metadata["parents"] as? [String]==["folder_id"],metadata["mimeType"]==nil,
                          let properties=metadata["appProperties"] as? [String:String],properties["clouddriveCreateIntent"] != nil else {throw StorageError.invalidOperation}
                    var copied=googleDriveItem("new_copy_id","dst");copied["mimeType"]="image/png";copied["appProperties"]=properties
                    copied["sha256Checksum"]=outcome == .wrongDigest ? String(repeating:"0",count:64) : digest
                    record=copied
                    if outcome == .lostReceipt {return try json(["error":["code":503]],status:503)}
                    if outcome == .wrongReceiptID {copied["id"]="unexpected_copy_id"}
                    return try json(copied)
                }
                if method=="GET",path=="/drive/v3/files/new_copy_id",let record {return try json(record)}
                // Any DELETE or replay is a failing test, including recovery of duplicates.
                throw StorageError.invalidOperation
            }catch{_unexpected=true;throw error}
        }
    }
}
