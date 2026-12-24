import Foundation
import CloudDriveContracts
import CloudDriveStorage
import CloudDriveCrypto
import CloudDriveVaultFormat
@main struct StandardDeepStandalone {
 static func main() async throws {
    let env=ProcessInfo.processInfo.environment
    let base=FileManager.default.temporaryDirectory.appendingPathComponent("cd-deep-only-" + UUID().uuidString)
    try FileManager.default.createDirectory(at:base,withIntermediateDirectories:true)
    defer {try? FileManager.default.removeItem(at:base)}
    // Only generated loopback harness endpoints, never production.
    func port(_ name:String)throws->Int{
       guard let p=env["CD_TEST_\(name)_PORT"].flatMap(Int.init),(1024...65535).contains(p)else{throw StorageError.notConfigured};return p
    }
    let session=URLSession(configuration:.ephemeral)
    var localWebDAV: (LocalWebDAVServer, String)?
    if env["CD_TEST_WEBDAV"] == "1" && env["CD_TEST_WEBDAV_PORT"] == nil {
       let server=LocalWebDAVServer.shared
       let local=base.appendingPathComponent("webdav-server")
       try FileManager.default.createDirectory(at:local,withIntermediateDirectories:true)
       server.start()
       let deadline=Date().addingTimeInterval(3)
       while !server.isRunning && Date()<deadline {try await Task.sleep(nanoseconds:50_000_000)}
       guard server.isRunning else{throw StorageError.notConfigured}
       let id="deep-"+UUID().uuidString
       server.register(vaultId:id,localURL:local)
       localWebDAV=(server,id)
    }
    defer {if let (server,id)=localWebDAV {server.unregister(vaultId:id);server.stop()}}
    let ca=try env["CD_TEST_FTPS_CA"].map{try String(contentsOfFile:$0,encoding:.utf8)}
    func make(_ name:String)throws->any StorageClient{
      if name=="WEBDAV",let (server,id)=localWebDAV {
        let c=WebDAVClient()
        c.configure(baseURL:server.baseURL(for:id),username:"local",password:"local")
        return WebDAVStorageClient(webDAVClient:c)
      }
      let p=try port(name)
      switch name{
      case "WEBDAV":
       return WebDAVStorageClient(config:WebDAVStorageConfig(baseURL:"http://127.0.0.1:\(p)",username:"fixture",password:"fixturepass"))
      case "S3":
       return S3StorageClient(config:S3StorageConfig(endpoint:"http://127.0.0.1:\(p)",bucket:"fixture",accessKey:"fixtureaccess",secretKey:"fixturesecret",usePathStyle:true),session:session)
      case "FTP","FTPS":
       return FTPStorageClient(config:FTPStorageConfig(host:"127.0.0.1",port:p,username:"fixture",password:"fixturepass",path:"/vault",useTLS:name=="FTPS",tlsCAPEM:name=="FTPS" ? ca:nil),managedWrites:true)
      case "SMB":
       guard let bridge=env["CD_TEST_SMB_BRIDGE"]else{throw StorageError.notConfigured}
       return try DirectSMBStorageClient(config:SMBStorageConfig(host:"127.0.0.1",share:"fixture",path:"/vault",username:"fixture",password:"fixturepass",port:p),managedWrites:true,bridgeURL:URL(fileURLWithPath:bridge))
      case "NFS":
       guard let bridge=env["CD_TEST_NFS_BRIDGE"]else{throw StorageError.notConfigured}
       return try DirectNFSStorageClient(host:"127.0.0.1",export:"/fixture",port:Int32(p),mountPort:Int32(p),uid:1000,gid:1000,subpath:"/vault",managedWrites:true,bridgeURL:URL(fileURLWithPath:bridge))
      default:throw StorageError.notConfigured
      }
    }
    var failures=0
    var count=0
    for name in ["WEBDAV","S3","FTP","FTPS","SMB","NFS"] where env["CD_TEST_\(name)_PORT"] != nil || (name=="WEBDAV" && localWebDAV != nil) {
      let client=try make(name), peer=try make(name)
      let root="/probe-"+UUID().uuidString
      try await client.createDirectory(path:root)
      failures += await runStandardProtocolDeepProbe(name:name=="WEBDAV" ? "WebDAV":name,client:client,peer:peer,localRoot:base,remoteRoot:root)
      count += 1
    }
    let expected=env["CD_TEST_EXPECTED_DEEP_COUNT"].flatMap(Int.init) ?? 1
    guard count==expected else{throw StorageError.invalidOperation}
    print("STANDALONE DEEP COMPLETE protocols=\(count) failures=\(failures)")
    if failures != 0 {exit(1)}
 }
}
