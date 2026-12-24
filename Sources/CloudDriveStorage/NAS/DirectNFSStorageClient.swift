import Foundation
import Darwin
import CloudDriveContracts

private final class NFSCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    let progress: ((Int64) -> Void)?
    init(progress: ((Int64) -> Void)? = nil) { self.progress = progress }
    func cancel() { lock.lock(); cancelled = true; lock.unlock() }
    func isCancelled() -> Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
}

private typealias NFSCancelCallback = @convention(c) (UnsafeMutableRawPointer?) -> Int32
private typealias NFSProgressCallback = @convention(c) (UnsafeMutableRawPointer?, Int64) -> Void
private typealias NFSSessionOpen = @convention(c) (
    UnsafePointer<CChar>?, UnsafePointer<CChar>?, Int32, Int32, Int32, UInt32, UInt32,
    UnsafeMutableRawPointer?, NFSCancelCallback?, UnsafeMutablePointer<UnsafeMutableRawPointer?>?
) -> Int32
private typealias NFSSessionExecute = @convention(c) (
    UnsafeMutableRawPointer?, Int32, UnsafePointer<CChar>?, UnsafePointer<CChar>?, UnsafePointer<CChar>?,
    Int64, UnsafeMutableRawPointer?, NFSCancelCallback?, NFSProgressCallback?, UnsafeMutablePointer<Int32>?
) -> Int32
private typealias NFSSessionClose = @convention(c) (UnsafeMutableRawPointer?, Int32) -> Void

/// Each transport instance is permanently bound to one endpoint/export/UID/GID.
/// Four mounted contexts maximum, never shared concurrently. Async waiting
/// callers do not consume blocked detached threads. Existing RPCs are never
/// automatically replayed after dispatch; a failed context is discarded.
private final class DirectNFSTransport: @unchecked Sendable {
    private struct Session: @unchecked Sendable { let pointer: UnsafeMutableRawPointer }
    private struct Idle { let session: Session; let since: UInt64 }
    private enum Reservation { case idle(Session), create, wait }
    private let handle: UnsafeMutableRawPointer
    private let openSession: NFSSessionOpen
    private let executeSession: NFSSessionExecute
    private let closeSession: NFSSessionClose
    private let poolLock=NSLock()
    private var idle:[Idle]=[]
    private var allocated=0
    // Some NFS servers are fragile under a burst of simultaneous cold mount
    // handshakes. Reserve at most one creator per immutable client; already
    // mounted contexts remain independently borrowable during that handshake.
    private var creationInProgress=false
    private let fixtureTrace:Bool
    private var fixtureActiveRPCs=0
    private var fixtureMaximumRPCs=0
    private var reaperScheduled=false
    private let maximumSessions=4
    private let idleNanoseconds:UInt64=30_000_000_000
    let host: String, export: String
    let version: Int32, port: Int32, mountPort: Int32
    let uid: UInt32, gid: UInt32
    init(host: String, export: String, version: Int32, port: Int32, mountPort: Int32, uid: UInt32, gid: UInt32, bridgeURL: URL) throws {
        guard !host.isEmpty, !host.contains("/"), export.hasPrefix("/"), [3,4].contains(version),
              (0...65535).contains(port), (0...65535).contains(mountPort),
              bridgeURL.isFileURL, bridgeURL.lastPathComponent == "libCloudDriveNFS.dylib",
              let h = dlopen(bridgeURL.path, RTLD_NOW | RTLD_LOCAL) else { throw StorageError.notConfigured }
        guard let open=dlsym(h,"cd_nfs_session_open"),let execute=dlsym(h,"cd_nfs_session_execute_progress"),
              let close=dlsym(h,"cd_nfs_session_close") else {dlclose(h);throw StorageError.notConfigured}
        handle=h;openSession=unsafeBitCast(open,to:NFSSessionOpen.self);executeSession=unsafeBitCast(execute,to:NFSSessionExecute.self)
        closeSession=unsafeBitCast(close,to:NFSSessionClose.self)
        self.host=host;self.export=export;self.version=version;self.port=port;self.mountPort=mountPort;self.uid=uid;self.gid=gid
        fixtureTrace = (host=="127.0.0.1" || host=="::1") && ProcessInfo.processInfo.environment["CD_TEST_NFS_TRACE"]=="1"
    }
    deinit {
        // An active borrowed session retains this transport via its task.
        // Deinitialization must not block a UI thread on dead unmount RPCs.
        for value in idle {closeSession(value.session.pointer,0)}
        dlclose(handle)
    }
    private func reserve()->Reservation {
        poolLock.lock();defer{poolLock.unlock()}
        if let value=idle.popLast(){return .idle(value.session)}
        guard allocated<maximumSessions,!creationInProgress else{return .wait}
        allocated+=1
        creationInProgress=true
        return .create
    }
    private func finishCreation(success:Bool) {
        poolLock.lock()
        creationInProgress=false
        if !success {allocated-=1}
        poolLock.unlock()
    }
    // Test-only counters. No production logging/IO and no credential data.
    private func fixtureRPCBegan() {
        guard fixtureTrace else{return}
        poolLock.lock();fixtureActiveRPCs+=1
        let previous=fixtureMaximumRPCs
        fixtureMaximumRPCs=max(fixtureMaximumRPCs,fixtureActiveRPCs)
        let high=fixtureMaximumRPCs
        poolLock.unlock()
        if high>previous {print("NFS_POOL_RPC_CONCURRENCY maximum=\(high)")}
    }
    private func fixtureRPCEnded() {
        guard fixtureTrace else{return}
        poolLock.lock();fixtureActiveRPCs-=1;poolLock.unlock()
    }
    private func freeSlot(){
        poolLock.lock();allocated-=1;poolLock.unlock()
    }
    private func scheduleReaperLocked() {
        guard !reaperScheduled,!idle.isEmpty else{return}
        reaperScheduled=true
        DispatchQueue.global(qos:.utility).asyncAfter(deadline:.now()+30){[weak self] in self?.reapIdle()}
    }
    private func reapIdle(){
        poolLock.lock()
        reaperScheduled=false
        let now=DispatchTime.now().uptimeNanoseconds
        let expired=idle.filter{now>=$0.since && now-$0.since>=idleNanoseconds}
        idle.removeAll{now>=$0.since && now-$0.since>=idleNanoseconds}
        scheduleReaperLocked()
        poolLock.unlock()
        // Keep each closing context counted until the close returns.
        for value in expired {
            DispatchQueue.global(qos:.utility).async { [self, session=value.session] in
                closeSession(session.pointer,1);freeSlot()
            }
        }
    }
    private func returnSession(_ session:Session,reusable:Bool){
        if reusable {
            poolLock.lock();idle.append(Idle(session:session,since:DispatchTime.now().uptimeNanoseconds))
            scheduleReaperLocked();poolLock.unlock()
        } else {
            closeSession(session.pointer,0);freeSlot()
        }
    }
    private func transportFailure(_ rc:Int32)->Bool {
        switch rc {
        case 0,-ENOENT,-EEXIST,-EACCES,-EPERM,-ENOTEMPTY,-EINVAL,-EFBIG,-ENOTDIR,-ENOSPC,-ENOTSUP,-ENAMETOOLONG:return false
        default:return true
        }
    }
    private func startSession(_ cancellation:NFSCancellation)->(Session?,Int32){
        let opaque=Unmanaged.passUnretained(cancellation).toOpaque()
        let callback:NFSCancelCallback={ptr in
            guard let ptr else{return 1}
            return Unmanaged<NFSCancellation>.fromOpaque(ptr).takeUnretainedValue().isCancelled() ? 1:0
        }
        var rc:Int32 = -EIO
        // All attempts here precede any file RPC dispatch.
        for attempt in 0..<3 {
            if cancellation.isCancelled(){return(nil,-ECANCELED)}
            var pointer:UnsafeMutableRawPointer?
            rc=host.withCString{h in export.withCString{e in
                openSession(h,e,version,port,mountPort,uid,gid,opaque,callback,&pointer)
            }}
            if rc==0 {
                guard let pointer else{return(nil,-EIO)}
                return(Session(pointer:pointer),0)
            }
            // If a synchronous mount timed out after cancellation, its
            // outcome is still pre-dispatch; return cancellation and release
            // the single creator reservation instead of retrying.
            if cancellation.isCancelled(){return(nil,-ECANCELED)}
            if !transportFailure(rc)||rc == -ECANCELED {break}
            // Bounded, cancellation-aware backoff between mount handshakes.
            let steps=attempt==0 ? 2:5
            if attempt<2 {for _ in 0..<steps {if cancellation.isCancelled(){return(nil,-ECANCELED)};usleep(100_000)}}
        }
        return(nil,rc)
    }
    private func borrow(_ cancellation:NFSCancellation) async -> (Session?,Int32) {
        while !cancellation.isCancelled() {
            switch reserve() {
            case .idle(let session):return(session,0)
            case .create:
                if fixtureTrace {print("NFS_POOL_CONNECT_BEGIN")}
                let result=await Task.detached(priority:.utility){[self] in startSession(cancellation)}.value
                if fixtureTrace {print("NFS_POOL_CONNECT_END rc=\(result.1)")}
                // Every outcome, including cancellation and failed/expired
                // handshakes, releases the creation gate exactly once.
                finishCreation(success:result.0 != nil)
                return result
            case .wait:
                do{try await Task.sleep(nanoseconds:50_000_000)}catch{return(nil,-ECANCELED)}
            }
        }
        return(nil,-ECANCELED)
    }
    func perform(_ operation: Int32, path: String, other: String = "", local: URL? = nil, maximum: Int64 = -1, progress: ((Int64) -> Void)? = nil) async throws {
        let cancellation=NFSCancellation(progress:progress)
        try await withTaskCancellationHandler(operation:{
            try Task.checkCancellation()
            var rc:Int32 = -EIO
            for attempt in 0..<2 {
                let (session,status)=await borrow(cancellation)
                guard let session else{rc=status;break}
                let result=await Task.detached(priority:.utility){[self] in
                    let opaque=Unmanaged.passUnretained(cancellation).toOpaque()
                    let callback:NFSCancelCallback={ptr in
                        guard let ptr else{return 1}
                        return Unmanaged<NFSCancellation>.fromOpaque(ptr).takeUnretainedValue().isCancelled() ? 1:0
                    }
                    let report:NFSProgressCallback={ptr,bytes in
                        guard let ptr else{return}
                        Unmanaged<NFSCancellation>.fromOpaque(ptr).takeUnretainedValue().progress?(bytes)
                    }
                    var dispatched:Int32=0
                    fixtureRPCBegan()
                    let result=path.withCString{p in other.withCString{o in (local?.path ?? "").withCString{l in
                        executeSession(session.pointer,operation,p,o,l,maximum,opaque,callback,progress==nil ? nil:report,&dispatched)
                    }}}
                    fixtureRPCEnded()
                    returnSession(session,reusable:!transportFailure(result))
                    return(result,dispatched)
                }.value
                rc=result.0
                if attempt==0,result.1==0,transportFailure(rc),rc != -ECANCELED,!cancellation.isCancelled(){continue}
                break
            }
            // A definite successful RPC remains successful even if a
            // cancellation arrived after the server returned its receipt.
            // Preserve actual network errors for unknown mutation handling.
            if rc == -ECANCELED { throw CancellationError() }
            switch rc {
            case 0: return
            case -ENOENT: throw StorageError.serverError(statusCode:404,message:"NFS object absent")
            case -EEXIST: throw StorageError.serverError(statusCode:412,message:"NFS object exists")
            case -EACCES,-EPERM: throw StorageError.permissionDenied
            case -ESTALE: throw StorageError.serverError(statusCode:412,message:"NFS object changed")
            case -ENOTEMPTY: throw StorageError.serverError(statusCode:409,message:"NFS directory is not empty")
            case -EINVAL,-EFBIG,-ENOTDIR: throw StorageError.invalidOperation
            case -ENOSPC: throw StorageError.serverError(statusCode:507,message:"NFS storage full")
            default: throw StorageError.networkError("NFS request failed (errno \(-rc))")
            }
        },onCancel:{cancellation.cancel()})
    }
}

/// A direct NFS network adapter, independent of system mounts and NAS vendors.
/// Externally implements StorageClient through the same transaction contract as FTP.
public final class DirectNFSStorageClient: RemoteFilesystemStorageClient {
    private let transport: DirectNFSTransport
    public init(host: String, export: String, version: Int32 = 3, port: Int32 = 2049,
                mountPort: Int32 = 0, uid: UInt32 = UInt32(getuid()), gid: UInt32 = UInt32(getgid()),
                subpath: String = "", managedWrites: Bool = false, bridgeURL: URL) throws {
        transport = try DirectNFSTransport(host: host, export: export, version: version, port: port, mountPort: mountPort, uid: uid, gid: gid, bridgeURL: bridgeURL)
        super.init(subpath: subpath, managedWrites: managedWrites, leaseIdentity: StorageConfiguration.nfs(NFSStorageConfig(host: host, export: export, path: subpath, version: version, port: port, mountPort: mountPort, uid: uid, gid: gid)).connectionIdentity)
    }
    override var allowsVerifiedSegmentedDownload: Bool { true }
    override func rawList(_ absolute: String, logicalPath: String) async throws -> [StorageResource] {
        let local = FileManager.default.temporaryDirectory.appendingPathComponent("nfs-list-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: local) }
        try await transport.perform(0, path: absolute, local: local, maximum: 16*1024*1024)
        let data = try Data(contentsOf: local)
        guard let text = String(data: data, encoding: .utf8) else { throw StorageError.invalidOperation }
        var output: [StorageResource] = [], names = Set<String>()
        let prefix = logicalPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        for row in text.split(separator: "\n") {
            let fields = row.split(separator: "\t", omittingEmptySubsequences: false)
            guard fields.count == 3, ["D","F"].contains(fields[0]), let size = Int64(fields[1]), size >= 0,
                  fields[2].count % 2 == 0 else { throw StorageError.invalidOperation }
            let hex = String(fields[2])
            var bytes = Data(); var i = hex.startIndex
            while i < hex.endIndex {
                let end = hex.index(i, offsetBy: 2)
                guard let b = UInt8(hex[i..<end], radix: 16) else { throw StorageError.invalidOperation }
                bytes.append(b); i=end
            }
            guard let name=String(data: bytes, encoding: .utf8), !name.isEmpty else { throw StorageError.invalidOperation }
            guard !name.contains("/"), !name.contains("\\"), !name.unicodeScalars.contains(where: {$0.value < 32 || $0.value == 127}),
                  names.insert(name).inserted else { throw StorageError.invalidOperation }
            let full = "/" + (prefix.isEmpty ? "" : prefix + "/") + name
            output.append(StorageResource(path: full, displayName: name, isDirectory: fields[0] == "D", contentLength: size))
        }
        return output
    }
    override func rawRead(_ path: String, _ local: URL, _ maximum: Int64) async throws { try await transport.perform(1, path: path, local: local, maximum: maximum) }
    override func rawReadRange(_ path: String, _ local: URL, _ offset: Int64, _ length: Int64) async throws {
        guard offset >= 0, length > 0, length <= 32*1024*1024, offset <= Int64.max - length else { throw StorageError.invalidOperation }
        try await transport.perform(7, path: path, other: String(offset), local: local, maximum: length)
    }
    override func rawWrite(_ path: String, _ local: URL) async throws { try await transport.perform(2, path: path, local: local) }
    override func rawWriteWithProgress(_ path: String, _ local: URL, _ progress: @escaping (Int64) -> Void) async throws {
        try await transport.perform(2, path: path, local: local, progress: progress)
    }
    override func rawMkdir(_ path: String) async throws { try await transport.perform(3, path: path) }
    override func rawRmdir(_ path: String) async throws { try await transport.perform(4, path: path) }
    override func rawUnlink(_ path: String) async throws { try await transport.perform(5, path: path) }
    override func rawRename(_ from: String, _ to: String, replacing: Bool) async throws { try await transport.perform(6, path: from, other: to) }
}
