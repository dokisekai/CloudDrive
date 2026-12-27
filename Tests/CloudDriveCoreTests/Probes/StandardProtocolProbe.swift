import Foundation
import CloudDriveContracts
import CloudDriveStorage
import CloudDriveCore
import CloudDriveVaultFormat
import CloudDriveCrypto

/// Optional real-server acceptance probe. Never run against configured user drives.
/// Endpoints must be loopback; fixture credentials and unique names only.
func runStandardProtocolProbe() async throws {
    setbuf(stdout, nil)
    let env = ProcessInfo.processInfo.environment
    let config = URLSessionConfiguration.ephemeral
    config.timeoutIntervalForRequest = 8
    config.timeoutIntervalForResource = 20
    let session = URLSession(configuration: config)
    defer { session.invalidateAndCancel() }
    let ftpsPEM = try env["CD_TEST_FTPS_CA"].map { try String(contentsOfFile: $0, encoding: .utf8) }
    var clients: [(String, any StorageClient)] = []
    var webdavFixture: (LocalWebDAVServer, String, URL)?
    if env["CD_TEST_WEBDAV"] == "1" {
        let server = LocalWebDAVServer.shared
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cd-webdav-protocol-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        server.start()
        let until = Date().addingTimeInterval(3)
        while !server.isRunning && Date() < until { try await Task.sleep(nanoseconds: 50_000_000) }
        guard server.isRunning else { throw StorageError.networkError("WebDAV test fixture failed to bind") }
        let id = "protocol-" + UUID().uuidString
        server.register(vaultId: id, localURL: dir)
        webdavFixture = (server,id,dir)
        let webdav = WebDAVClient()
        webdav.configure(baseURL: server.baseURL(for: id), username: "local", password: "local")
        clients.append(("WebDAV", WebDAVStorageClient(webDAVClient: webdav)))
    }
    if let port = env["CD_TEST_WEBDAV_PORT"].flatMap(Int.init), (1024...65535).contains(port) {
        clients.append(("WebDAV", WebDAVStorageClient(config: WebDAVStorageConfig(
            baseURL: "http://127.0.0.1:\(port)", username: "fixture", password: "fixturepass"))))
    }
    defer {
        if let (server,id,dir) = webdavFixture {
            server.unregister(vaultId: id); server.stop()
            try? FileManager.default.removeItem(at: dir)
        }
    }
    if let port = env["CD_TEST_S3_PORT"].flatMap(Int.init), (1024...65535).contains(port) {
        clients.append(("S3", try StandardProtocolRegistry.qualifiedClient(configuration: .s3(S3StorageConfig(endpoint: "http://127.0.0.1:\(port)", bucket: "fixture", accessKey: "fixtureaccess", secretKey: "fixturesecret", usePathStyle: true, rootPrefix: "/", qualifiedProtocol: true)), session: session)))
    }
    if let port = env["CD_TEST_FTP_PORT"].flatMap(Int.init), (1024...65535).contains(port) {
        clients.append(("FTP", try StandardProtocolRegistry.qualifiedClient(configuration: .ftp(FTPStorageConfig(host: "127.0.0.1", port: port, username: "fixture", password: "fixturepass", path: "/vault", qualifiedProtocol: true, cooperatingNamespace: true)))))
    }
    if let port = env["CD_TEST_FTPS_PORT"].flatMap(Int.init), (1024...65535).contains(port), let ca = ftpsPEM {
        clients.append(("FTPS", try StandardProtocolRegistry.qualifiedClient(configuration: .ftp(FTPStorageConfig(host: "127.0.0.1", port: port, username: "fixture", password: "fixturepass", path: "/vault", useTLS: true, qualifiedProtocol: true, cooperatingNamespace: true, tlsCAPEM: ca)))))
    }
    if let port = env["CD_TEST_SMB_PORT"].flatMap(Int.init), (1024...65535).contains(port), let bridge = env["CD_TEST_SMB_BRIDGE"] {
        clients.append(("SMB", try StandardProtocolRegistry.qualifiedClient(configuration: .smb(SMBStorageConfig(host: "127.0.0.1", share: "fixture", path: "/vault", username: "fixture", password: "fixturepass", port: port, qualifiedProtocol: true, cooperatingNamespace: true)), smbBridgeURL: URL(fileURLWithPath: bridge))))
    }
    if let port = env["CD_TEST_NFS_PORT"].flatMap(Int32.init), (1024...65535).contains(port),
       let bridge = env["CD_TEST_NFS_BRIDGE"] {
        clients.append(("NFS", try StandardProtocolRegistry.qualifiedClient(configuration: .nfs(NFSStorageConfig(host: "127.0.0.1", export: "/fixture", path: "/vault", port: port, mountPort: port, uid: 1000, gid: 1000, qualifiedProtocol: true, cooperatingNamespace: true)), bridgeURL: URL(fileURLWithPath: bridge))))
    }
    func independentClient(_ name: String, dataPath: String = "/vault") throws -> any StorageClient {
        switch name {
        case "WebDAV":
            if let port = env["CD_TEST_WEBDAV_PORT"].flatMap(Int.init), (1024...65535).contains(port) {
                return WebDAVStorageClient(config: WebDAVStorageConfig(baseURL: "http://127.0.0.1:\(port)",
                    username: "fixture", password: "fixturepass"))
            }
            guard let (server,id,_) = webdavFixture else { throw StorageError.notConfigured }
            let c = WebDAVClient()
            c.configure(baseURL: server.baseURL(for: id), username: "local", password: "local")
            return WebDAVStorageClient(webDAVClient: c)
        case "S3":
            let port = Int(env["CD_TEST_S3_PORT"]!)!
            return S3StorageClient(config: S3StorageConfig(endpoint: "http://127.0.0.1:\(port)", bucket: "fixture", accessKey: "fixtureaccess", secretKey: "fixturesecret", usePathStyle: true), session: session)
        case "FTP", "FTPS":
            let tls = name == "FTPS"
            let port = Int(env[tls ? "CD_TEST_FTPS_PORT" : "CD_TEST_FTP_PORT"]!)!
            return FTPStorageClient(config: FTPStorageConfig(host: "127.0.0.1", port: port, username: "fixture", password: "fixturepass", path: dataPath, useTLS: tls, tlsCAPEM: tls ? ftpsPEM : nil), managedWrites: true)
        case "SMB":
            return try DirectSMBStorageClient(config: SMBStorageConfig(host: "127.0.0.1", share: "fixture", path: dataPath, username: "fixture", password: "fixturepass", port: Int(env["CD_TEST_SMB_PORT"]!)!), managedWrites: true, bridgeURL: URL(fileURLWithPath: env["CD_TEST_SMB_BRIDGE"]!))
        case "NFS":
            let port = Int32(env["CD_TEST_NFS_PORT"]!)!
            return try DirectNFSStorageClient(host: "127.0.0.1", export: "/fixture", port: port, mountPort: port, uid: 1000, gid: 1000, subpath: dataPath, managedWrites: true, bridgeURL: URL(fileURLWithPath: env["CD_TEST_NFS_BRIDGE"]!))
        default: throw StorageError.notConfigured
        }
    }
    guard !clients.isEmpty || env["CD_TEST_NFS_NEGATIVE"] == "1" else { throw StorageError.invalidOperation }
    var fails = 0
    let base = FileManager.default.temporaryDirectory.appendingPathComponent("cd-protocol-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: base) }
    if env["CD_TEST_PLAIN_VFS_ONLY"] == "1" {
        for (name, client) in clients {
            fails += await runStandardProtocolDirectMappingProbe(name: name, writerClient: client,
                readerClient: try independentClient(name), localRoot: base)
        }
        guard !clients.isEmpty, fails == 0 else { throw VFSError.fileOperationFailed("Direct mount qualification failures: \(fails)") }
        print("DIRECT MAPPING QUALIFICATION COMPLETE: \(clients.count) protocols, zero failures")
        return
    }
    if env["CD_TEST_VAULT_TRASH_ONLY"] == "1" {
        // The loopback-only standard protocol harness supplies isolated
        // credentials and temporary roots; never use mounted user vaults.
        for (name, client) in clients {
            fails += await runStandardProtocolTrashProbe(name: name, writerClient: client,
                readerClient: try independentClient(name), localRoot: base,
                remoteRoot: "/trash-qualification-" + UUID().uuidString)
        }
        guard fails == 0 else { throw VFSError.fileOperationFailed("Trash qualification failures: \(fails)") }
        print("VAULT TRASH QUALIFICATION COMPLETE: \(clients.count) protocols, zero failures")
        return
    }
    if env["CD_TEST_DIRECTORY_MOVE_ONLY"] == "1" {
        for (name, client) in clients {
            fails += await runStandardDirectoryMoveProbe(name: name, writerClient: client,
                readerClient: try independentClient(name), localRoot: base)
        }
        guard fails == 0 else { throw VFSError.fileOperationFailed("Directory pointer move probes failed: \(fails)") }
        print("DIRECTORY MOVE COMPLETE: \(clients.count) protocols, zero failures")
        return
    }
    if env["CD_TEST_FINDER_NAMESPACE_ONLY"] == "1" {
        for (name, client) in clients {
            fails += await runStandardFinderNamespaceProbe(name: name, writerClient: client,
                readerClient: try independentClient(name), localRoot: base)
        }
        guard fails == 0 else { throw VFSError.fileOperationFailed("Finder namespace stages failed: \(fails)") }
        print("FINDER NAMESPACE COMPLETE: \(clients.count) protocols, zero failures")
        return
    }
    if env["CD_TEST_STRESS_ONLY"] == "1" {
        try await runStandardProtocolConcurrentStress(clients: clients, base: base)
        return
    }
    if env["CD_TEST_DOWNLOAD_ONLY"] == "1" {
        let payload = base.appendingPathComponent("resume-fixture")
        // Deterministic nonuniform payload so a wrong random offset cannot
        // accidentally match a uniform test file.
        var sample = Data(count: 16 * 1024 * 1024 + 37)
        sample.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
            var state: UInt32 = 0x9e3779b9
            for offset in 0..<raw.count {
                state ^= state << 13; state ^= state >> 17; state ^= state << 5
                raw[offset] = UInt8(truncatingIfNeeded: state)
            }
        }
        try sample.write(to: payload)
        for (name, client) in clients {
            let remote = "/resume-" + UUID().uuidString
            let destination = base.appendingPathComponent("received-" + name)
            var uploadProgress: [Double] = []
            let uploadProof = try await client.uploadFile(localURL: payload, to: remote, mode: .createIfAbsent, progress: { uploadProgress.append($0) })
            print("PROTOCOL TRACE \(name) upload proof=\(uploadProof != nil) callbacks=\(uploadProgress.count) first=\(uploadProgress.first ?? -1) last=\(uploadProgress.last ?? -1) intermediate=\(uploadProgress.filter { $0 > 0 && $0 < 1 }.count)")
            guard let proof = uploadProof,
                  uploadProgress.filter({ $0 > 0 && $0 < 1 }).count >= (["WebDAV", "S3"].contains(name) ? 1 : 2),
                  uploadProgress.last == 1,
                  !uploadProgress.dropLast().contains(1),
                  zip(uploadProgress, uploadProgress.dropFirst()).allSatisfy({ $0 <= $1 }) else {
                throw StorageError.invalidOperation
            }
            var progress: [Double] = []
            let pinned = try await client.downloadFile(path: remote, to: destination, expectedETag: proof, maximumBytes: Int64(sample.count)) { progress.append($0) }
            print("PROTOCOL TRACE \(name) download proof=\(pinned == proof) callbacks=\(progress.count) intermediate=\(progress.filter { $0 > 0 && $0 < 1 }.count) last=\(progress.last ?? -1) range=\(client.capabilities.supportsResumableDownload)")
            guard pinned == proof, try Data(contentsOf: destination) == sample,
                  progress.filter({ $0 > 0 && $0 < 1 }).count >= (["WebDAV", "S3"].contains(name) ? 1 : 2),
                  progress.last == 1,
                  client.capabilities.supportsRandomAccessDownload == ["WebDAV", "S3"].contains(name),
                  client.capabilities.supportsVerifiedSegmentedDownload == ["SMB", "NFS", "FTP", "FTPS"].contains(name),
                  !client.capabilities.supportsResumableUpload else {
                throw StorageError.invalidOperation
            }
            print("PROTOCOL PASS \(name) 16 MiB+37 verified upload+full download with real progress")
            // Arbitrary non-sequential offsets, including crossing the native
            // assembly boundary, and clipped end of file. Unsupported direct
            // random access is serviced by verified complete snapshot fallback.
            let offsets: [(Int64, Int64)] = [(8*1024*1024-7, 8*1024*1024+19), (0, 13), (Int64(sample.count)-5, Int64(sample.count)+11), (4*1024*1024+29, 4*1024*1024+127)]
            for (start, end) in offsets {
                let bytes = try await client.downloadRange(path: remote, range: start...end, expectedETag: proof)
                guard bytes == sample.subdata(in: Int(start)..<min(sample.count, Int(end)+1)) else { throw StorageError.invalidOperation }
            }
            do {
                _ = try await client.downloadRange(path: remote, range: 0...13, expectedETag: "\"stale-fixture\"")
                throw StorageError.invalidOperation
            } catch let failure as StorageError {
                guard failure.isPreconditionFailure else { throw failure }
            } catch WebDAVError.serverError(let code) where code == 412 {}
            print("PROTOCOL PASS \(name) abstract random reads at disjoint offsets, EOF clipping and stale revision rejection")
            try await client.delete(path: remote, expectedETag: proof)
        }
        return
    }
    let first = base.appendingPathComponent("first"), second = base.appendingPathComponent("second")
    let original = Data("fixture original bytes".utf8), replacement = Data("different fixture bytes".utf8)
    try original.write(to: first)
    try replacement.write(to: second)
    func check(_ label: String, _ action: () async throws -> Bool) async {
        do {
            if try await action() { print("PROTOCOL PASS \(label)") }
            else { fails += 1; print("PROTOCOL FAIL \(label)") }
        } catch {
            fails += 1
            print("PROTOCOL FAIL \(label) error=\(String(describing: type(of: error))) status=\((error as? StorageError)?.statusCode ?? 0) detail=\(error.localizedDescription)")
        }
    }
    func rejects412(_ action: () async throws -> Void) async -> Bool {
        do { try await action(); return false }
        catch { return (error as? StorageError)?.statusCode == 412 }
    }
    await check("Registry legacy configuration remains disabled") {
        let legacy = StorageConfiguration.smb(SMBStorageConfig(host: "127.0.0.1", share: "fixture"))
        guard !legacy.isEnabled else { return false }
        do { _ = try StandardProtocolRegistry.qualifiedClient(configuration: legacy); return false }
        catch StorageError.notSupported { return true }
        catch { return false }
    }
    await check("Registry connection identities distinguish ports paths TLS and UID without secrets") {
        let a = StorageConfiguration.ftp(FTPStorageConfig(host: "nas.test", port: 21, username: "fixture", password: "secretfixture", path: "/One"))
        let b = StorageConfiguration.ftp(FTPStorageConfig(host: "nas.test", port: 21, username: "fixture", password: "secretfixture", path: "/one"))
        let c = StorageConfiguration.ftp(FTPStorageConfig(host: "nas.test", port: 21, username: "fixture", password: "secretfixture", path: "/One", useTLS: true))
        let d = StorageConfiguration.ftp(FTPStorageConfig(host: "nas.test", port: 2121, username: "fixture", password: "secretfixture", path: "/One"))
        let e = StorageConfiguration.nfs(NFSStorageConfig(host: "nas.test", export: "/share", uid: 1, gid: 2))
        let f = StorageConfiguration.nfs(NFSStorageConfig(host: "nas.test", export: "/share", uid: 2, gid: 2))
        return Set([a,b,c,d,e,f].map(\.connectionIdentity)).count == 6 && !a.connectionIdentity.contains("secretfixture") && a.withoutSecrets.connectionIdentity == a.connectionIdentity
    }
    if env["CD_TEST_NFS_NEGATIVE"] == "1" {
        await check("NFS refuses ordinary local directory") {
            let client = NFSStorageClient(mountPoint: base.path, export: "127.0.0.1:/fixture")
            return try await !client.testConnection()
        }
    }
    for (name, client) in clients {
        let root = "/probe-\(UUID().uuidString)", file = root + "/fixture.bin", moved = root + "/moved.bin"
        var etag: String?
        await check(name + " connect") { try await client.testConnection() }
        if ["SMB", "FTP", "FTPS", "NFS"].contains(name) {
            await check(name + " root namespace rejects unsafe writes without leaving data") {
                let rootClient = try independentClient(name, dataPath: "/")
                let target = "/forbidden-root-write-" + UUID().uuidString
                do {
                    _ = try await rootClient.uploadFile(localURL: first, to: target, mode: .createIfAbsent, progress: {_ in})
                    return false
                } catch StorageError.notSupported {
                    return try await !rootClient.exists(path: target)
                } catch { return false }
            }
        } else {
            await check(name + " live data root refuses mutating qualification by default") {
                do { _ = try await StorageCapabilityProbe.verifyReadWrite(client: client); return false }
                catch StorageError.notSupported { return true }
                catch { return false }
            }
        }
        await check(name + " explicit read/write capability qualification") { try await StorageCapabilityProbe.verifyReadWrite(client: client, dedicatedScratch: true) }
        await check(name + " mkdir/list") {
            try await client.createDirectory(path: root)
            return try await client.listDirectory(path: root).isEmpty
        }
        await check(name + " create and strong revision") {
            etag = try await client.uploadFile(localURL: first, to: file, mode: .createIfAbsent, progress: {_ in})
            return (try? StorageContentVerification.mutationETag(etag, required: true)) != nil
        }
        await check(name + " legacy Finder revision presentation and pinned read") {
            guard let tag = etag, let canonical = ContentRevision.canonicalStrongETag(tag) else { return false }
            let bare = String(canonical.dropFirst().dropLast())
            guard ContentRevision.sameVersion(Data(("etag:"+bare).utf8), Data(ContentRevision.tokenForETag(tag).utf8), observedETags: [tag]),
                  !ContentRevision.sameStrongETag("W/"+canonical, canonical) else { return false }
            let meta = FileMetadata(fileId: file, name: "fixture.bin", parentId: root, isDirectory: false, syncStatus: .synced, etag: bare, remoteETag: tag)
            guard FileCloudState(metadata: meta, remoteETag: nil, hasLocalBytes: true, isDirectory: false, isExcluded: false).isMostRecentVersionDownloaded else { return false }
            let out = base.appendingPathComponent(name + "-legacy-revision")
            let delivered = try await client.downloadFile(path: file, to: out, expectedETag: canonical, progress: {_ in})
            return try ContentRevision.sameStrongETag(delivered, canonical) && Data(contentsOf: out) == original
        }
        await check(name + " duplicate create rejected") {
            await rejects412 { _ = try await client.uploadFile(localURL: second, to: file, mode: .createIfAbsent, progress: {_ in}) }
        }
        await check(name + " download bytes") {
            let out = base.appendingPathComponent(name + "-out")
            try await client.downloadFile(path: file, to: out, progress: {_ in})
            return try Data(contentsOf: out) == original
        }
        await check(name + " stale replace rejected") {
            await rejects412 { _ = try await client.uploadFile(localURL: second, to: file, mode: .replace(expectedETag: "\"stale-fixture\""), progress: {_ in}) }
        }
        await check(name + " revision-pinned upload proof") {
            guard let etag else { return false }
            return try await client.verifyUploadedContent(localURL: first, remotePath: file) == etag
        }
        await check(name + " stale range rejected") {
            await rejects412 { _ = try await client.downloadRange(path: file, range: 0...3, expectedETag: "\"stale-fixture\"") }
        }
        await check(name + " current range") {
            guard let etag else { return false }
            return try await client.downloadRange(path: file, range: 0...3, expectedETag: etag) == original.prefix(4)
        }
        await check(name + " replace with current revision") {
            guard let etag else { return false }
            let updated = try await client.uploadFile(localURL: second, to: file, mode: .replace(expectedETag: etag), progress: {_ in})
            return updated != nil && updated != etag
        }
        await check(name + " stale delete rejected") {
            await rejects412 { try await client.delete(path: file, expectedETag: "\"stale-fixture\"") }
        }
        await check(name + " verified source copy rejects stale version") {
            let destination = root + "/stale-source-copy"
            guard await rejects412({ _ = try await client.copyVerifiedSource(from: file, to: destination, sourceETag: "\"stale-fixture\"") }) else { return false }
            return try await !client.exists(path: destination)
        }
        await check(name + " verified source copy returns exact content") {
            guard let revision = try await client.remoteFileProbe(path: file)?.etag else { return false }
            let destination = root + "/verified-copy"
            _ = try await client.copyVerifiedSource(from: file, to: destination, sourceETag: revision)
            let local = base.appendingPathComponent(name + "-verified-copy")
            try await client.downloadFile(path: destination, to: local, progress: {_ in})
            return try Data(contentsOf: local) == replacement
        }
        await check(name + " traversal rejected") {
            do { _ = try await client.exists(path: root + "/../escape"); return false }
            catch { return true }
        }
        await check(name + " bounded read preserves destination") {
            let out = base.appendingPathComponent(name + "-bounded")
            try original.write(to: out)
            do { _ = try await client.downloadFile(path: file, to: out, expectedETag: nil, maximumBytes: 2, progress: {_ in}); return false }
            catch { return try Data(contentsOf: out) == original }
        }
        await check(name + " copy rejects existing destination") {
            let destination = root + "/copy.bin"
            _ = try await client.copy(from: file, to: destination, expectedETag: nil)
            let out = base.appendingPathComponent(name + "-copy")
            try await client.downloadFile(path: destination, to: out, progress: {_ in})
            guard try Data(contentsOf: out) == replacement else { return false }
            return await rejects412 { _ = try await client.copy(from: file, to: destination, expectedETag: nil) }
        }
        await check(name + " cancelled read preserves destination") {
            let out = base.appendingPathComponent(name + "-cancelled")
            try original.write(to: out)
            let cancelled = await Task {
                withUnsafeCurrentTask { $0?.cancel() }
                do { try await client.downloadFile(path: file, to: out, progress: {_ in}); return false }
                catch { return true }
            }.value
            guard cancelled else { return false }
            return try Data(contentsOf: out) == original
        }
        await check(name + " move and delete") {
            guard let revision = try await client.remoteFileProbe(path: file)?.etag else { return false }
            try await client.move(from: file, to: moved, expectedETag: revision)
            let srcExists = try await client.exists(path: file)
            let dstExists = try await client.exists(path: moved)
            guard !srcExists, dstExists, let movedTag = try await client.remoteFileProbe(path: moved)?.etag else { return false }
            try await client.delete(path: moved, expectedETag: movedTag)
            return try await !client.exists(path: moved)
        }
        if name == "FTP" || name == "FTPS" {
            let tls = name == "FTPS"
            if let port = env[tls ? "CD_TEST_FTPS_PORT" : "CD_TEST_FTP_PORT"].flatMap(Int.init) {
                await check(name + " wrong fixture password rejected") {
                    let invalid = FTPStorageClient(config: FTPStorageConfig(host: "127.0.0.1", port: port, username: "fixture", password: "incorrect-fixture", useTLS: tls, tlsCAPEM: tls ? ftpsPEM : nil))
                    do { return try await !invalid.testConnection() }
                    catch StorageError.authenticationFailed { return true }
                    catch { return false }
                }
            }
        }
        if name == "S3", let port = env["CD_TEST_S3_PORT"].flatMap(Int.init) {
            await check("S3 wrong credential rejected") {
                let invalid = S3StorageClient(config: S3StorageConfig(endpoint: "http://127.0.0.1:\(port)", bucket: "fixture", accessKey: "bad-fixture", secretKey: "bad-fixture", usePathStyle: true), session: session)
                do { return try await !invalid.testConnection() } catch { return true }
            }
        }
        if name == "WebDAV", let (server,_,_) = webdavFixture {
            await check("WebDAV explicit unregistered vault cannot fall back to another vault") {
                let invalid = WebDAVClient()
                invalid.configure(baseURL: server.baseURL(for: "unregistered-" + UUID().uuidString), username: "local", password: "local")
                let storage = WebDAVStorageClient(webDAVClient: invalid)
                do { return try await !storage.testConnection() } catch { return true }
            }
        }
        if name == "NFS", let port = env["CD_TEST_NFS_PORT"].flatMap(Int32.init), let bridge = env["CD_TEST_NFS_BRIDGE"] {
            await check("NFS distinct unauthorized uid cannot read private fixture directory") {
                let other = try DirectNFSStorageClient(host: "127.0.0.1", export: "/fixture", port: port, mountPort: port, uid: 1001, gid: 1001, subpath: "/vault", bridgeURL: URL(fileURLWithPath: bridge))
                do { _ = try await other.listDirectory(path: root); return false }
                catch StorageError.permissionDenied { return true }
                catch { return false }
            }
        }
        if name == "FTPS", let port = env["CD_TEST_FTPS_PORT"].flatMap(Int.init) {
            await check("FTPS untrusted certificate rejected") {
                let untrusted = FTPStorageClient(config: FTPStorageConfig(host: "127.0.0.1", port: port, username: "fixture", password: "fixturepass", useTLS: true))
                do { return try await !untrusted.testConnection() } catch { return true }
            }
            await check("FTPS plaintext connection rejected") {
                let plain = FTPStorageClient(config: FTPStorageConfig(host: "127.0.0.1", port: port, username: "fixture", password: "fixturepass"))
                do { return try await !plain.testConnection() } catch { return true }
            }
        }
        if name == "SMB", let smb = client as? DirectSMBStorageClient, let bridge = env["CD_TEST_SMB_BRIDGE"] {
            let bridgeURL = URL(fileURLWithPath: bridge)
            await check("SMB configured missing subdirectory rejected") {
                var config = smb.config; config.path = "/missing-" + UUID().uuidString
                let invalid = try DirectSMBStorageClient(config: config, bridgeURL: bridgeURL)
                do { return try await !invalid.testConnection() } catch { return true }
            }
            await check("SMB unmanaged config denies writes") {
                let unmanaged = try DirectSMBStorageClient(config: smb.config, bridgeURL: bridgeURL)
                do { _ = try await unmanaged.uploadFile(localURL: first, to: root + "/unmanaged", mode: .createIfAbsent, progress: {_ in}); return false }
                catch StorageError.notSupported { return true }
                catch { return false }
            }
            await check("SMB foreign lease not removed or bypassed") {
                var cfg = smb.config; cfg.path = "/foreign-lease"
                let locked = try DirectSMBStorageClient(config: cfg, managedWrites: true, bridgeURL: bridgeURL)
                do { _ = try await locked.uploadFile(localURL: first, to: "/never-write", mode: .createIfAbsent, progress: {_ in}); return false }
                catch { return (error as? StorageError)?.statusCode == 423 }
            }
            await check("SMB incorrect fixture login rejected") {
                var cfg = smb.config; cfg.password = "invalid-fixture"
                let invalid = try DirectSMBStorageClient(config: cfg, bridgeURL: bridgeURL)
                do { return try await !invalid.testConnection() } catch { return true }
            }
        }
        if name == "FTPS", let original = client as? FTPStorageClient {
            await check("FTPS self-signed peer without connection-specific trust rejected") {
                var config = original.config; config.tlsCAPEM = nil
                let untrusted = FTPStorageClient(config: config)
                do { return try await !untrusted.testConnection() } catch { return true }
            }
            await check("FTPS explicit CA does not bypass hostname validation") {
                var config = original.config; config.host = "localhost"
                let mismatch = FTPStorageClient(config: config)
                do { return try await !mismatch.testConnection() } catch { return true }
            }
            await check("FTPS malformed certificate rejected") {
                var config = original.config; config.tlsCAPEM = "-----BEGIN CERTIFICATE-----\nAAAA\n-----END CERTIFICATE-----"
                let invalid = FTPStorageClient(config: config)
                do { return try await !invalid.testConnection() } catch { return true }
            }
            await check("FTPS certificate configuration round trips without global trust") {
                let data = try JSONEncoder().encode(original.config)
                return try JSONDecoder().decode(FTPStorageConfig.self, from: data).tlsCAPEM == original.config.tlsCAPEM
            }
        }
        if ["WebDAV", "S3", "SMB", "FTP", "FTPS", "NFS"].contains(name) {
            await check(name + " independent clients concurrent create only one succeeds") {
                let peer = try independentClient(name)
                let race = root + "/race.bin"
                let successes = await withTaskGroup(of: Bool.self) { group in
                    for (payload, writer) in [(first, client), (second, peer)] {
                        group.addTask {
                            do { _ = try await writer.uploadFile(localURL: payload, to: race, mode: .createIfAbsent, progress: {_ in}); return true }
                            catch { return false }
                        }
                    }
                    var results = [Bool]()
                    for await ok in group { results.append(ok) }
                    return results.filter { $0 }.count
                }
                return successes == 1
            }
            let key = try VFSEncryption().generateMasterKey().0
            let vault = root + "/vault"
            let format = CryptomatorFormat(masterkey: key, storageClient: client, basePath: vault)
            let reader = CryptomatorFormat(masterkey: key, storageClient: client, basePath: vault)
            await check(name + " encrypted file independent read and ciphertext verification") {
                let rootDir = try format.getDirPath(dirId: Data())
                try await client.createDirectory(path: vault)
                try await client.createDirectory(path: vault + "/d")
                try await client.createDirectory(path: rootDir)
                _ = try await format.uploadFile(localURL: first, name: "中文测试.txt", parentDirId: Data(), mode: .createIfAbsent)
                let (remote, _, _, _) = try format.getFileRemotePath(name: "中文测试.txt", parentDirId: Data())
                let cipherURL = base.appendingPathComponent("cipher")
                try await client.downloadFile(path: remote, to: cipherURL, progress: {_ in})
                let cipher = try Data(contentsOf: cipherURL)
                guard cipher != original, cipher.count > original.count else { return false }
                let out = base.appendingPathComponent("decrypted")
                _ = try await reader.downloadFile(remotePath: remote, to: out)
                return try Data(contentsOf: out) == original
            }
            var dirItem: VirtualFileItem?
            await check(name + " encrypted directory create/list") {
                dirItem = try await format.createDirectory(name: "目录", parentDirId: Data())
                let entries = try await reader.listDirectory(dirId: Data())
                return entries.contains { $0.name == "目录" && $0.isDirectory }
            }
            await check(name + " encrypted directory delete") {
                guard let item = dirItem, let remote = item.remotePath else { return false }
                try await format.deleteItem(remotePath: remote, dirIdData: format.dirIdData(from: item.id))
                return !(try await reader.listDirectory(dirId: Data())).contains { $0.name == "目录" }
            }
        }
        await check(name + " unified browser detects vault directory and isolates siblings") {
            let browseRoot = root + "/browse"
            try await client.createDirectory(path: browseRoot)
            try await client.createDirectory(path: browseRoot + "/同名库")
            try await client.createDirectory(path: browseRoot + "/普通目录")
            _ = try await client.uploadFile(localURL: first, to: browseRoot + "/同名库/vault.cryptomator", mode: .createIfAbsent, progress: {_ in})
            let result = try await StorageDirectoryBrowser.browse(client: client, path: browseRoot)
            return !result.currentIsVault && result.folders.count == 2
                && result.folders.contains { $0.name == "同名库" && $0.isVault }
                && result.folders.contains { $0.name == "普通目录" && !$0.isVault }
        }
        if env["CD_TEST_DEEP"] == "1" {
            fails += await runStandardProtocolDeepProbe(name: name, client: client, peer: try independentClient(name), localRoot: base, remoteRoot: root + "/deep")
        }
        if env["CD_TEST_VFS"] == "1" {
            fails += await runStandardProtocolVFSProbe(name: name, writerClient: client, readerClient: try independentClient(name), localRoot: base, remoteRoot: root + "/vfs")
        }
        // Fixture server root is temporary and discarded by the shell harness.
    }
    print("PROTOCOL SUMMARY failures=\(fails)")
    if fails > 0 { throw StorageError.invalidOperation }
}

private final class ConcurrentDriverProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Double] = []
    func record(_ value: Double) { lock.withLock { values.append(value) } }
    var isConfirmed: Bool { lock.withLock {
        values.last == 1 && !values.dropLast().contains(1) &&
        values.allSatisfy { $0.isFinite && $0 >= 0 && $0 <= 1 } &&
        zip(values, values.dropFirst()).allSatisfy { $0 <= $1 }
    } }
}

/// Shared-client concurrency regression; all traffic is isolated. Every task
/// carries a unique path, nonuniform bytes, focused progress recorder and proof.
private func runStandardProtocolConcurrentStress(clients: [(String, any StorageClient)], base: URL) async throws {
    let jobs = 4
    let rounds = 3
    for (name, client) in clients {
        for round in 0..<rounds {
            let id = UUID().uuidString
            let inputs: [(URL, Data, String)] = try (0..<jobs).map { index in
                var data = Data(count: (2 + index) * 1024 * 1024 + round + 17)
                data.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
                    var state = UInt32(0x9e3779b9) ^ UInt32(100 * round + index + 1)
                    for offset in 0..<raw.count {
                        state ^= state << 13; state ^= state >> 17; state ^= state << 5
                        raw[offset] = UInt8(truncatingIfNeeded: state)
                    }
                }
                let file = base.appendingPathComponent("stress-" + id + "-source-" + String(index))
                try data.write(to: file)
                return (file, data, "/stress-" + id + "-" + String(index))
            }
            let tags = try await withThrowingTaskGroup(of: (Int, String).self) { group in
                for index in inputs.indices {
                    let (source, _, remote) = inputs[index]
                    group.addTask {
                        let progress = ConcurrentDriverProgress()
                        guard let proof = try await client.uploadFile(localURL: source, to: remote, mode: .createIfAbsent, progress: progress.record),
                              ContentRevision.canonicalStrongETag(proof) != nil, progress.isConfirmed else {
                            throw StorageError.invalidOperation
                        }
                        return (index, proof)
                    }
                }
                var proofs = [Int: String]()
                for try await (index, proof) in group { proofs[index] = proof }
                return proofs
            }
            guard tags.count == jobs, Set(tags.values).count == jobs else { throw StorageError.invalidOperation }
            try await withThrowingTaskGroup(of: Void.self) { group in
                for index in inputs.indices {
                    let (_, expected, remote) = inputs[index]
                    guard let tag = tags[index] else { throw StorageError.invalidOperation }
                    let destination = base.appendingPathComponent("stress-" + id + "-received-" + String(index))
                    group.addTask {
                        let progress = ConcurrentDriverProgress()
                        let observed = try await client.downloadFile(path: remote, to: destination, expectedETag: tag,
                            maximumBytes: Int64(expected.count), progress: progress.record)
                        guard observed == tag, try Data(contentsOf: destination) == expected, progress.isConfirmed else {
                            throw StorageError.invalidOperation
                        }
                        let start = Int64(expected.count / 2 + index)
                        let end = start + 4095
                        let range = try await client.downloadRange(path: remote, range: start...end, expectedETag: tag)
                        guard range == expected.subdata(in: Int(start)..<Int(end + 1)) else { throw StorageError.invalidOperation }
                        // A stale read must not overwrite the materialized good file.
                        do {
                            _ = try await client.downloadFile(path: remote, to: destination, expectedETag: "\"stress-stale\"", maximumBytes: Int64(expected.count), progress: {_ in})
                            throw StorageError.invalidOperation
                        } catch let error as StorageError {
                            guard error.isPreconditionFailure else { throw error }
                        } catch WebDAVError.serverError(let code) where code == 412 {}
                        guard try Data(contentsOf: destination) == expected else { throw StorageError.invalidOperation }
                    }
                }
                try await group.waitForAll()
            }
            for index in inputs.indices {
                try await client.delete(path: inputs[index].2, expectedETag: tags[index])
                guard try await !client.exists(path: inputs[index].2) else { throw StorageError.invalidOperation }
                try FileManager.default.removeItem(at: inputs[index].0)
                try FileManager.default.removeItem(at: base.appendingPathComponent("stress-" + id + "-received-" + String(index)))
            }
            print("STRESS PASS \(name) round \(round+1)/\(rounds): four shared-client concurrent uploads/downloads, random reads, stale-read destination protection and conditional cleanup")
        }
    }
}
