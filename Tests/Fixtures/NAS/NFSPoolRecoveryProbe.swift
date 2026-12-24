import Foundation
import CloudDriveContracts
import CloudDriveStorage

// Standalone lower-layer test: use only a fresh disposable loopback export.
@main struct NFSPoolRecoveryProbe {
    static func main() async throws {
        let arguments=CommandLine.arguments
        guard arguments.count==4,let port=Int32(arguments[1]),(1024...65535).contains(port),
              arguments[3].hasPrefix("/private/tmp/clouddrive-nfs-pool-recovery.") else {throw StorageError.invalidOperation}
        let control=URL(fileURLWithPath:arguments[3])
        let client=try DirectNFSStorageClient(host:"127.0.0.1",export:"/fixture",port:port,mountPort:port,uid:1000,gid:1000,subpath:"/vault",managedWrites:true,bridgeURL:URL(fileURLWithPath:arguments[2]))
        func mark(_ name:String)throws{try Data().write(to:control.appendingPathComponent(name),options:.atomic)}
        func wait(_ name:String)async throws{
            for _ in 0..<2400 {
                if FileManager.default.fileExists(atPath:control.appendingPathComponent(name).path){return}
                try await Task.sleep(nanoseconds:50_000_000)
            }
            throw StorageError.networkError("fixture control deadline")
        }

        // Pause the private fixture before any mount is established. Cancel a
        // connection creator and a waiter while its handshake is blocked.
        // After resumption, four cold callers must borrow fresh sessions.
        try mark("cold_ready");try await wait("cold_paused")
        let creator=Task {try await client.listDirectoryMetadata(path:"/")}
        try await Task.sleep(nanoseconds:250_000_000)
        let waiter=Task {try await client.listDirectoryMetadata(path:"/")}
        try await Task.sleep(nanoseconds:100_000_000)
        waiter.cancel();creator.cancel()
        for task in [creator,waiter] {
            do{_ = try await task.value;throw StorageError.invalidOperation}
            catch is CancellationError {}
        }
        try mark("cold_cancelled");try await wait("cold_resumed")
        let coldOK=await withTaskGroup(of:Bool.self){group in
            for _ in 0..<4 {group.addTask{do{return try await client.listDirectoryMetadata(path:"/").isEmpty}catch{return false}}}
            var all=true;for await value in group{all=all && value};return all
        }
        guard coldOK else{throw StorageError.invalidOperation}
        print("NFS POOL PASS cold creator/waiter cancellation released gate; four fresh callers recovered")

        let file=control.appendingPathComponent("sample")
        let bytes=Data((0..<1_048_613).map{UInt8($0%251)})
        try bytes.write(to:file)
        let path="/pool-recovery-" + UUID().uuidString
        guard let tag=try await client.uploadFile(localURL:file,to:path,mode:.createIfAbsent,progress:{_ in}) else{throw StorageError.invalidOperation}
        // Real shared transport stress, four simultaneous callers.
        for _ in 0..<1500 {
            let ok=await withTaskGroup(of:Bool.self){ group in
                for _ in 0..<4 {group.addTask{ do{return try await client.exists(path:path)}catch{return false}}}
                var all=true; for await value in group {all = all && value};return all
            }
            guard ok else{throw StorageError.invalidOperation}
        }
        print("NFS POOL PASS 6000 shared-client stat requests")
        try mark("ready");try await wait("paused")
        let failuresProtected=await withTaskGroup(of:Bool.self){group in
            for i in 0..<4{group.addTask{
                let out=control.appendingPathComponent("interrupted-\(i)")
                let sentinel=Data("destination preserved".utf8)
                do{
                    try sentinel.write(to:out)
                    do{_ = try await client.downloadFile(path:path,to:out,expectedETag:tag,maximumBytes:Int64(bytes.count),progress:{_ in});return false}
                    catch{return try Data(contentsOf:out)==sentinel}
                }catch{return false}
            }}
            var all=true;for await value in group{all=all && value};return all
        }
        guard failuresProtected else{throw StorageError.invalidOperation}
        print("NFS POOL PASS four interrupted downloads preserved old destinations")
        try mark("failed");try await wait("resumed")
        let out=control.appendingPathComponent("recovered")
        guard try await client.downloadFile(path:path,to:out,expectedETag:tag,maximumBytes:Int64(bytes.count),progress:{_ in})==tag,
              try Data(contentsOf:out)==bytes,
              try await client.downloadRange(path:path,range:65533...65560,expectedETag:tag)==bytes.subdata(in:65533..<65561) else{throw StorageError.invalidOperation}
        print("NFS POOL PASS original client remounted; exact pinned download and range recovered")
        try await client.delete(path:path,expectedETag:tag)
        guard try await !client.exists(path:path)else{throw StorageError.invalidOperation}
        print("NFS POOL PASS confirmed fixture cleanup")
    }
}
