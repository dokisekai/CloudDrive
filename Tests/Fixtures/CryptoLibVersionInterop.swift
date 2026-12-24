import Foundation
import CryptoKit
import CryptomatorCryptoLib

struct Failure: Error { let reason: String }
func check(_ yes: Bool, _ reason: String) throws { if !yes { throw Failure(reason: reason) } }
func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
@main struct Interop {
    static func main() async throws {
        let args=CommandLine.arguments
        try check(args.count == 3, "usage mode fixture")
        let root=URL(fileURLWithPath:args[2],isDirectory:true)
        let fm=FileManager.default
        let raw=Array(UInt8(0)...UInt8(63))
        let key=try Masterkey.createFromRaw(rawKey:raw)
        let names=["ordinary.txt","汉字-é-😀.txt",String(repeating:"长",count:80)+".dat"]
        let sizes=[0,1,32767,32768,32769,100003,1048579]
        for version in [7,8] {
            let scheme:CryptorScheme=version==7 ? .sivCtrMac : .sivGcm
            let dir=root.appendingPathComponent("format-"+String(version),isDirectory:true)
            let id=Data("synthetic-dir-identity".utf8)
            if args[1]=="write" {
                try fm.createDirectory(at:dir,withIntermediateDirectories:true)
                let mk=try MasterkeyFile.lock(masterkey:key,vaultVersion:version,passphrase:"fixture-old-pass",scryptCostParam:1024)
                try mk.write(to:dir.appendingPathComponent("masterkey.cryptomator"))
            }
            let mk=try MasterkeyFile.withContentFromURL(url:dir.appendingPathComponent("masterkey.cryptomator"))
            let recovered=try mk.unlock(passphrase:"fixture-old-pass")
            try check(recovered.rawKey==raw,"masterkey compatibility")
            let cryptor=Cryptor(masterkey:recovered,scheme:scheme)
            let info=[try cryptor.encryptDirId(id)]+(try names.map{try cryptor.encryptFileName($0,dirId:id)})
            let infoURL=dir.appendingPathComponent("names.json")
            if args[1]=="write" {
                try JSONEncoder().encode(info).write(to:infoURL)
            } else {
                let old=try JSONDecoder().decode([String].self,from:Data(contentsOf:infoURL))
                try check(old==info,"directory digest or encrypted filename changed")
                for (index,name) in names.enumerated() {try check(try cryptor.decryptFileName(old[index+1],dirId:id)==name,"filename decryption")}
            }
            for size in sizes {
                let bytes=Data((0..<size).map{UInt8(($0*31+17)%251)})
                let cipher=dir.appendingPathComponent("cipher-\(size)")
                let clear=dir.appendingPathComponent("clear-\(size)-"+UUID().uuidString)
                defer {try? fm.removeItem(at:clear)}
                if args[1]=="write" {
                    try bytes.write(to:clear)
                    try await cryptor.encryptContent(from:clear,to:cipher)
                } else {
                    try await cryptor.decryptContent(from:cipher,to:clear)
                    try check(digest(try Data(contentsOf:clear))==digest(bytes),"payload mismatch \(size)")
                }
            }
            print("PASS format \(version) \(args[1]) masterkey, directory ID, 3 names, 7 payload sizes")
        }
    }
}
