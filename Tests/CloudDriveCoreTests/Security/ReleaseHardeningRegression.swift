import Foundation
import CryptoKit
import SQLite3
@testable import CloudDriveSecurity
import CloudDriveContracts
@testable import CloudDriveStorage
@testable import CloudDriveSupport

private final class AuditRemoteFixture: RemoteFilesystemStorageClient {
    var dirs: Set<String> = ["/", "/vault"]
    var contents: [String:Data] = ["/vault/a":Data("a".utf8),"/vault/b":Data("bb".utf8)]
    var readCount = 0
    var failOwnerWriteAfterSuccess = false
    var failOwnerRelease = false
    init() { super.init(subpath:"/vault",managedWrites:true,leaseIdentity:"audit-"+UUID().uuidString) }
    override func rawList(_ absolute: String, logicalPath: String) async throws -> [StorageResource] {
        guard dirs.contains(absolute) else { throw StorageError.notFound }
        let files = contents.filter { parent($0.key)==absolute }.map { StorageResource(path:child(logicalPath,($0.key as NSString).lastPathComponent),displayName:($0.key as NSString).lastPathComponent,isDirectory:false,contentLength:Int64($0.value.count)) }
        let folders = dirs.filter { $0 != absolute && parent($0)==absolute }.map { StorageResource(path:child(logicalPath,($0 as NSString).lastPathComponent),displayName:($0 as NSString).lastPathComponent,isDirectory:true,contentLength:0) }
        return files + folders
    }
    override func rawRead(_ path: String,_ local: URL,_ maximum: Int64) async throws {
        readCount += 1
        guard let data=contents[path] else { throw StorageError.notFound }
        if maximum >= 0 && data.count > maximum { throw StorageError.invalidOperation }
        try data.write(to:local,options:.withoutOverwriting)
    }
    override func rawWrite(_ path: String,_ local: URL) async throws {
        guard dirs.contains(parent(path)) else { throw StorageError.notFound }
        contents[path]=try Data(contentsOf:local)
        if failOwnerWriteAfterSuccess && path.hasSuffix("/owner") { failOwnerWriteAfterSuccess=false;throw StorageError.networkError("injected owner response lost") }
    }
    override func rawMkdir(_ path:String) async throws {
        guard dirs.contains(parent(path)) else { throw StorageError.notFound }
        guard dirs.insert(path).inserted else { throw StorageError.serverError(statusCode:412,message:"exists") }
    }
    override func rawRmdir(_ path:String) async throws {
        guard !contents.keys.contains(where:{$0.hasPrefix(path+"/")}), !dirs.contains(where:{$0.hasPrefix(path+"/")}) else { throw StorageError.invalidOperation }
        dirs.remove(path)
    }
    override func rawRename(_ from:String,_ to:String,replacing:Bool=false) async throws {
        guard dirs.contains(parent(to)) else { throw StorageError.notFound }
        guard !dirs.contains(to), contents[to] == nil else { throw StorageError.invalidOperation }
        if let bytes = contents.removeValue(forKey:from) { contents[to] = bytes; return }
        guard dirs.remove(from) != nil, !dirs.contains(where:{$0.hasPrefix(from+"/")}), !contents.keys.contains(where:{$0.hasPrefix(from+"/")}) else { throw StorageError.invalidOperation }
        dirs.insert(to)
    }
    override func rawUnlink(_ path:String) async throws {
        if failOwnerRelease && path.hasSuffix("/owner") { throw StorageError.networkError("injected release failure") }
        contents.removeValue(forKey:path)
    }
}

func runReleaseHardeningRegressionTests() async throws {
    func check(_ condition: Bool, _ text:String) throws { if !condition { throw NSError(domain:"ReleaseHardening",code:1,userInfo:[NSLocalizedDescriptionKey:text]) } }
    let nas=AuditRemoteFixture()
    let metadata=try await nas.listDirectoryMetadata(path:"/")
    try check(metadata.count==2 && nas.readCount==0,"NAS metadata browse must not download files")
    let current=try await nas.currentResource(path:"/a")
    try check(current?.etag != nil && nas.readCount==1,"Only the exact requested object receives a content proof")
    let lock=nas.child(try nas.transactionRoot(),NASFileTransaction.lockName)
    try check(!lock.hasPrefix("/vault/"),"Lease is outside configured vault")
    nas.failOwnerWriteAfterSuccess=true
    var ran=false
    do { try await nas.withMutation {ran=true} } catch {}
    try check(!ran && !nas.dirs.contains(lock),"Lost owner reply must clear the proven own lock without executing mutation")
    nas.failOwnerRelease=true
    let result=try await nas.withMutation { "confirmed" }
    try check(result=="confirmed" && nas.dirs.contains(lock),"Confirmed mutation must not fail only due to cleanup")
    nas.failOwnerRelease=false
    let next=try await nas.withMutation { "next" }
    try check(next=="next" && !nas.dirs.contains(lock),"Recover finished own lease before next write")
    let a=StorageConfiguration.s3(S3StorageConfig(bucket:"b",accessKey:"fake",secretKey:"fake",rootPrefix:"a//b"))
    let b=StorageConfiguration.s3(S3StorageConfig(bucket:"b",accessKey:"fake",secretKey:"fake",rootPrefix:"a/b"))
    try check(a.connectionIdentity != b.connectionIdentity,"S3 exact prefix identities must be distinct")
    let host="fixture.invalid"
    let f1=StorageConfiguration.ftp(FTPStorageConfig(host:host,port:21,username:"u",password:"p",path:"/vault",useTLS:true))
    let f2=StorageConfiguration.ftp(FTPStorageConfig(host:host,port:21,username:"other",password:"p",path:"/vault/child",useTLS:false))
    try check(f1.overlapsCooperatingNamespace(with:f2),"Overlapping cooperating roots cannot be independent leases")
    // Seed a legacy, synthetic v1 ciphertext without reading a real UUID/DB.
    let oldProvider=SecureEnvelope._platformUUIDProvider
    SecureEnvelope._platformUUIDProvider = { "release-audit-fixture-v1" }
    SecureEnvelope._resetKeyForTesting()
    defer { SecureEnvelope._platformUUIDProvider=oldProvider; SecureEnvelope._resetKeyForTesting() }
    let dbFile=FileManager.default.temporaryDirectory.appendingPathComponent("audit-credential-"+UUID().uuidString+".db")
    defer { for suffix in ["","-wal","-shm"] {try? FileManager.default.removeItem(atPath:dbFile.path+suffix)} }
    let db=CredentialsDB(dbPath:dbFile)
    var handle:OpaquePointer?
    guard sqlite3_open(dbFile.path,&handle)==SQLITE_OK, let handle else { throw StorageError.invalidOperation }
    defer {sqlite3_close(handle)}
    let legacy=SymmetricKey(data:SHA256.hash(data:Data("release-audit-fixture-v1|net.aabg.CloudDrive.secure-envelope".utf8)))
    let cipher=try AES.GCM.seal(Data("fixture legacy".utf8),using:legacy).combined!.base64EncodedString()
    try check(sqlite3_exec(handle,"INSERT INTO credentials(key,encrypted_value,updated_at) VALUES('audit-legacy','\(cipher)',0);",nil,nil,nil)==SQLITE_OK,"Seed encrypted legacy record")
    try check(try db.get("audit-legacy")=="fixture legacy","Legacy credential must remain readable")
    var stmt:OpaquePointer?
    guard sqlite3_prepare_v2(handle,"SELECT encrypted_value FROM credentials WHERE key='audit-legacy';",-1,&stmt,nil)==SQLITE_OK else {throw StorageError.invalidOperation}
    guard sqlite3_step(stmt)==SQLITE_ROW,let text=sqlite3_column_text(stmt,0) else {sqlite3_finalize(stmt);throw StorageError.invalidOperation}
    let migrated=String(cString:text);sqlite3_finalize(stmt)
    try check(SecureEnvelope.isVersion2(migrated),"Legacy credential migrated to v2 after successful decrypt")
    try check(sqlite3_exec(handle,"INSERT INTO credentials(key,encrypted_value,updated_at) VALUES('audit-other','\(migrated)',0);",nil,nil,nil)==SQLITE_OK,"Seed row swap fixture")
    var swappedRejected=false
    do { _ = try db.get("audit-other") } catch CredentialsDBError.decryptFailed {swappedRejected=true}
    try check(swappedRejected,"Context-bound ciphertext must reject a different database row")
    let encrypted=SecureEnvelope.encrypt("fixture-secret",context:"credentials:one")
    try check(encrypted != nil && encrypted.flatMap { SecureEnvelope.decrypt($0,context:"credentials:one") }=="fixture-secret","Protected credential round trip")
    try check(encrypted.flatMap { SecureEnvelope.decrypt($0,context:"credentials:two") }==nil,"Swapped credential encrypted row must be rejected")
    let http=HTTPURLResponse(url:URL(string:"https://fixture.invalid")!,statusCode:429,httpVersion:"HTTP/1.1",headerFields:["Retry-After":"120"])!
    let advice=StorageRetryAdvice.throttledResponse(http)
    try check(advice.flatMap{StorageRetryAdvice.retryDelay($0)}==120,"Retry-After must survive protocol abstraction")
    try check(StorageContentVerification.mayHaveCommitted(StorageError.indeterminateMutation("commit response lost")),"Unknown mutation must require proof")
    try check(!StorageContentVerification.mayHaveCommitted(StorageError.networkError("preflight")),"Preflight network failure is not an attempted mutation")
    let circuit=StorageCircuitBreaker(failureThreshold:1,cooldownSeconds:5)
    let start=Date()
    circuit.recordFailure(for:"fixture",now:start)
    try check(!circuit.allowRequest(for:"fixture",now:start),"Failed connection must enter cooldown")
    try check(circuit.allowRequest(for:"fixture",now:start.addingTimeInterval(6)),"Circuit allows a single recovery probe")
    try check(!circuit.allowRequest(for:"fixture",now:start.addingTimeInterval(6)),"Concurrent recovery probes must not stampede")
    circuit.recordSuccess(for:"fixture")
    try check(circuit.allowRequest(for:"fixture"),"Successful probe reopens the connection")
    print("Release hardening: all focused boundary checks passed")
}

/// Real HTTP 307 redirect injection; run only against the dedicated loopback fixture.
func runS3RedirectHardeningRegression() async throws {
    guard let raw=ProcessInfo.processInfo.environment["CD_AUDIT_S3_REDIRECT_PORT"],
          let port=Int(raw),(1...65535).contains(port) else { throw StorageError.invalidOperation }
    let fixture=FileManager.default.temporaryDirectory.appendingPathComponent("redirect-proof-"+UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:fixture) }
    try Data("only synthetic fixture bytes".utf8).write(to:fixture,options:.withoutOverwriting)
    let client=S3StorageClient(config:S3StorageConfig(endpoint:"http://127.0.0.1:\(port)",bucket:"fixture",accessKey:"fixture",secretKey:"fixture",usePathStyle:true))
    var rejected=false
    do { _ = try await client.uploadFile(localURL:fixture,to:"/probe",mode:.createIfAbsent,progress:{_ in}) }
    catch let e as StorageError where e.statusCode == 307 { rejected=true }
    guard rejected else { throw StorageError.invalidOperation }
    print("S3 PUT rejects cross-origin redirect before forwarding content")
}
