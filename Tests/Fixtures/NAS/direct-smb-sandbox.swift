import Foundation
import Darwin
typealias Call = @convention(c) (UnsafePointer<CChar>?,Int32,UnsafePointer<CChar>?,UnsafePointer<CChar>?,UnsafePointer<CChar>?,UnsafePointer<CChar>?,Int32,UnsafePointer<CChar>?,UnsafePointer<CChar>?,UnsafePointer<CChar>?,Int64,UnsafeMutableRawPointer?,(@convention(c)(UnsafeMutableRawPointer?)->Int32)?) -> Int32
let port=Int32(CommandLine.arguments[1])!
guard let bridge=Bundle.main.privateFrameworksURL?.appendingPathComponent("libCloudDriveSMB.dylib"),
      let h=dlopen(bridge.path,RTLD_NOW|RTLD_LOCAL),let symbol=dlsym(h,"cd_smb_execute") else{print("SMB bridge load failed");exit(2)}
let call=unsafeBitCast(symbol,to:Call.self)
func op(_ n:Int32,_ path:String,_ other:String="",_ local:URL?=nil,_ maximum:Int64 = -1) {
    let rc="127.0.0.1".withCString{host in "fixture".withCString{share in "fixture".withCString{user in
        "fixturepass".withCString{pw in "".withCString{domain in path.withCString{p in other.withCString{o in (local?.path ?? "").withCString{l in
            call(host,port,share,user,pw,domain,n,p,o,l,maximum,nil,nil)
        }}}}
    }}}}
    print("Sandbox direct SMB op",n,"result",rc);fflush(stdout)
    if rc != 0 {exit(3)}
}
let work=FileManager.default.temporaryDirectory.appendingPathComponent("cd-smb-sandbox-"+UUID().uuidString)
try FileManager.default.createDirectory(at:work,withIntermediateDirectories:true)
defer{try? FileManager.default.removeItem(at:work);dlclose(h)}
let first=work.appendingPathComponent("first"),second=work.appendingPathComponent("second"),out=work.appendingPathComponent("out")
let a=Data("sandbox fixture bytes".utf8),b=Data("sandbox replacement".utf8)
try a.write(to:first);try b.write(to:second)
op(3,"/sandbox-direct");op(2,"/sandbox-direct/a","",first)
op(1,"/sandbox-direct/a","",out,Int64(a.count))
guard try Data(contentsOf:out)==a else{exit(4)}
try FileManager.default.removeItem(at:out)
op(6,"/sandbox-direct/a","/sandbox-direct/b",nil,0)
op(2,"/sandbox-direct/next","",second)
op(6,"/sandbox-direct/next","/sandbox-direct/b",nil,1)
op(1,"/sandbox-direct/b","",out,Int64(b.count))
guard try Data(contentsOf:out)==b else{exit(5)}
op(5,"/sandbox-direct/b");op(4,"/sandbox-direct")
print("PROTOCOL PASS SMB actual signed App Sandbox direct create/read/write/rename/replace/delete")
