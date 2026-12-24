import Foundation
import CloudDriveContracts
import CloudDriveStorage
@main struct Probe {
 static func main() async throws {
  let a=CommandLine.arguments
  guard a.count==4, let port=Int32(a[1]),a[3].hasPrefix("/private/tmp/clouddrive-nfs-unknown-write.") else{throw StorageError.invalidOperation}
  let root=URL(fileURLWithPath:a[3]), source=root.appendingPathComponent("expected-source")
  let bytes=Data((0..<65536).map{UInt8($0%251)})
  let stream=OutputStream(url:source,append:false)!
  stream.open()
  for _ in 0..<256 {
    guard bytes.withUnsafeBytes({stream.write($0.bindMemory(to:UInt8.self).baseAddress!,maxLength:bytes.count)})==bytes.count else{throw StorageError.invalidOperation}
  }
  stream.close()
  let client=try DirectNFSStorageClient(host:"127.0.0.1",export:"/fixture",port:port,mountPort:port,uid:1000,gid:1000,subpath:"/vault",managedWrites:true,bridgeURL:URL(fileURLWithPath:a[2]))
  let target="/unknown-write-test"
  guard try await client.currentResource(path:target)==nil else{throw StorageError.invalidOperation}
  do {
   _=try await client.uploadFile(localURL:source,to:target,mode:.createIfAbsent,progress:{progress in
    let marker=root.appendingPathComponent("write-dispatched")
    if progress>0 && progress<0.99 && !FileManager.default.fileExists(atPath:marker.path) {
       try? Data(String(progress).utf8).write(to:marker,options:.atomic)
       for _ in 0..<600 {
        if FileManager.default.fileExists(atPath:root.appendingPathComponent("server-stopped").path){break}
        Thread.sleep(forTimeInterval:0.05)
       }
    }
   })
   fatalError("Unknown-write fixture unexpectedly returned success")
  } catch let error as StorageError {
   guard FileManager.default.fileExists(atPath:root.appendingPathComponent("server-stopped").path) else{throw error}
   print("NFS UNKNOWN WRITE observed error: \(error)")
  }
  guard try source.resourceValues(forKeys:[.fileSizeKey]).fileSize==16_777_216 else{throw StorageError.invalidOperation}
  try Data().write(to:root.appendingPathComponent("write-failed"))
  for _ in 0..<2400 {
    if FileManager.default.fileExists(atPath:root.appendingPathComponent("server-restarted").path){break}
    try await Task.sleep(nanoseconds:50_000_000)
  }
  guard FileManager.default.fileExists(atPath:root.appendingPathComponent("server-restarted").path),
        try await client.currentResource(path:target)==nil,
        try await client.listDirectoryMetadata(path:"/").isEmpty else{throw StorageError.invalidOperation}
  print("NFS UNKNOWN WRITE PASS same original client verified final target absence after server restart; no replay, source retained")
 }
}
