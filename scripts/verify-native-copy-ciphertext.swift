// Independent read-only native-copy verifier for a disposable ciphertext snapshot.
// Links only CryptomatorCryptoLib/scrypt, not CloudDrive code.
// Compile with the prebuilt official library objects (see copy acceptance doc).
import Foundation
import CryptoKit
import CryptomatorCryptoLib

struct CheckError: Error { let message: String }
func require(_ value: Bool, _ message: String) throws {
    guard value else { throw CheckError(message: message) }
}
struct Manifest: Decodable {
    struct File: Decodable { let size: Int; let sha256: String }
    let mount: String
    let run: String
    let files: [String:File]
    let directories: [String]
}
struct OperationPhase: Decodable {
    let phase: String
    let passed: Bool
    let manifest: Manifest
    let expectedFiles: [String:Manifest.File]
    let expectedDirectories: [String]
}
func hex<D: Sequence>(_ digest: D) -> String where D.Element == UInt8 {
    digest.map { String(format:"%02x", $0) }.joined()
}
func base64url(_ data: Data) -> String {
    data.base64EncodedString().replacingOccurrences(of:"+",with:"-").replacingOccurrences(of:"/",with:"_")
}
func copied(_ path: String) -> String {
    var parts=path.split(separator:"/").map(String.init)
    parts[1]="CopyDestination"
    return parts.joined(separator:"/")
}
func run() async throws {
    let isImport=CommandLine.arguments.count == 4 && CommandLine.arguments[3] == "--local-import"
    let isMatrix=CommandLine.arguments.count == 4 && CommandLine.arguments[3] == "--operation-matrix"
    try require(CommandLine.arguments.count == 3 || isImport || isMatrix,"Usage: verifier <exact isolated snapshot> <manifest> [--local-import|--operation-matrix]; synthetic passphrase on stdin")
    let root=URL(fileURLWithPath:CommandLine.arguments[1]).standardizedFileURL
    let data=try Data(contentsOf:URL(fileURLWithPath:CommandLine.arguments[2]))
    let manifest: Manifest
    if isMatrix {
        let phase=try JSONDecoder().decode(OperationPhase.self,from:data)
        try require(phase.passed && ["scaffold","added","modified","copied","renamed","moved","deleted"].contains(phase.phase),"Matrix requires accepted phase report")
        manifest=Manifest(mount:phase.manifest.mount,run:phase.manifest.run,files:phase.expectedFiles,directories:phase.expectedDirectories)
    } else { manifest=try JSONDecoder().decode(Manifest.self,from:data) }
    let allowed = isMatrix ? ["WebDAV","S3","SMB","FTP","FTPS","NFS"].flatMap { ["CloudDrive-CD-Live-"+$0,"CloudDrive-CD-Live-"+$0+"-MBP"] } : ["CloudDrive-CD-Live-WebDAV","CloudDrive-CD-Live-WebDAV-MBP"]
    try require(allowed.contains(manifest.mount) &&
        root.lastPathComponent == String(manifest.mount.dropFirst("CloudDrive-".count)) &&
        root.deletingLastPathComponent().lastPathComponent == "independent" &&
        manifest.run.range(of:isMatrix ? "^CD-operation-matrix-[A-Za-z0-9-]{1,65}$" : (isImport ? "^CD-native-import-[A-Za-z0-9-]{1,65}$" : "^CD-native-copy-[A-Za-z0-9-]{1,65}$"),options:.regularExpression) != nil,
        "Refusing non-isolated ciphertext snapshot")
    guard let passphrase=readLine(), !passphrase.isEmpty else {throw CheckError(message:"Synthetic passphrase required")}
    let key=try MasterkeyFile.withContentFromURL(url:root.appendingPathComponent("masterkey.cryptomator")).unlock(passphrase:passphrase)
    // This fixture uses the official SIV_GCM scheme.
    let cryptor=Cryptor(masterkey:key,scheme:.sivGcm)
    let fm=FileManager.default
    let temp=fm.temporaryDirectory.appendingPathComponent("CD-independent-copy-"+UUID().uuidString)
    try fm.createDirectory(at:temp,withIntermediateDirectories:false)
    defer {try? fm.removeItem(at:temp)}
    func decrypt(_ encrypted:URL) async throws -> Data {
        let dst=temp.appendingPathComponent(UUID().uuidString)
        defer {try? fm.removeItem(at:dst)}
        try await cryptor.decryptContent(from:encrypted,to:dst)
        return try Data(contentsOf:dst)
    }
    func contentDirectory(_ id:Data) throws -> URL {
        let digest=try cryptor.encryptDirId(id)
        return root.appendingPathComponent("d").appendingPathComponent(String(digest.prefix(2))).appendingPathComponent(String(digest.dropFirst(2)))
    }
    func pointer(_ url:URL) async throws -> Data {
        let bytes=try Data(contentsOf:url.appendingPathComponent("dir.c9r"))
        guard let raw=String(data:bytes,encoding:.utf8),UUID(uuidString:raw) != nil else {throw CheckError(message:"Invalid directory pointer")}
        let dir=try contentDirectory(bytes)
        let backup=try await decrypt(dir.appendingPathComponent("dirid.c9r"))
        try require(backup==bytes,"Directory ID backup does not authenticate to pointer")
        return bytes
    }
    let rootDirectory=try contentDirectory(Data())
    let runCipher=try cryptor.encryptFileName(manifest.run,dirId:Data())+".c9r"
    let runId=try await pointer(rootDirectory.appendingPathComponent(runCipher))
    var directoryIDs:Set<Data>=[runId]
    var files:[String:Manifest.File]=[:], dirs=Set<String>()
    var longNames=0
    func walk(_ id:Data,_ prefix:String) async throws {
        let content=try contentDirectory(id)
        let entries=try fm.contentsOfDirectory(at:content,includingPropertiesForKeys:[.isDirectoryKey,.isSymbolicLinkKey])
        for entry in entries {
            let label=entry.lastPathComponent
            if label=="dirid.c9r" {continue}
            let attrs=try entry.resourceValues(forKeys:[.isDirectoryKey,.isSymbolicLinkKey])
            try require(attrs.isSymbolicLink != true,"Unexpected link in ciphertext")
            var name=label
            let shortened=label.hasSuffix(".c9s")
            if shortened {
                longNames+=1
                name=try String(contentsOf:entry.appendingPathComponent("name.c9s"),encoding:.utf8)
                try require(name.hasSuffix(".c9r"),"Missing original encrypted name suffix")
                let expected=base64url(Data(Insecure.SHA1.hash(data:Data(name.utf8))))+".c9s"
                try require(expected==label,"Long filename wrapper does not follow SHA-1/base64url format")
            }
            try require(name.hasSuffix(".c9r"),"Unexpected ciphertext entry")
            let plain=try cryptor.decryptFileName(String(name.dropLast(4)),dirId:id).precomposedStringWithCanonicalMapping
            let path=prefix.isEmpty ? plain : prefix+"/"+plain
            try require(!dirs.contains(path) && files[path]==nil,"Duplicate decrypted name")
            if attrs.isDirectory==true && fm.fileExists(atPath:entry.appendingPathComponent("dir.c9r").path) {
                let childID=try await pointer(entry)
                try require(directoryIDs.insert(childID).inserted,"Directory ID referenced more than once")
                let names=Set(try fm.contentsOfDirectory(atPath:entry.path))
                try require(names == (shortened ? ["dir.c9r","name.c9s"] : ["dir.c9r"]),"Unexpected directory entry files")
                dirs.insert(path)
                try await walk(childID,path)
            } else {
                try require(attrs.isDirectory != true || shortened,"Unexpected unshortened folder")
                if shortened { try require(Set(try fm.contentsOfDirectory(atPath:entry.path)) == ["name.c9s","contents.c9r"],"Unexpected long file sidecar") }
                let plaintext=try await decrypt(shortened ? entry.appendingPathComponent("contents.c9r") : entry)
                files[path]=Manifest.File(size:plaintext.count,sha256:hex(SHA256.hash(data:plaintext)))
            }
        }
    }
    try await walk(runId,"")
    var expected=manifest.files
    var expectedDirs=Set(manifest.directories)
    if !isImport && !isMatrix {
        for (path, row) in manifest.files {expected[copied(path)]=row}
        expectedDirs.formUnion(manifest.directories.map(copied))
        for group in Set(manifest.files.keys.compactMap{ $0.split(separator:"/").first.map(String.init) }) {
            expectedDirs.insert(group); expectedDirs.insert(group+"/CopySource"); expectedDirs.insert(group+"/CopyDestination")
        }
    }
    try require(Set(files.keys)==Set(expected.keys),"Missing or unexpected decoded files")
    try require(dirs==expectedDirs,"Missing or unexpected decoded directories")
    for (path,row) in expected {
        try require(files[path]?.size==row.size && files[path]?.sha256==row.sha256,"Decoded content mismatch")
    }
    print("PASS official cryptolib independent decryption: files=\(files.count), directories=\(dirs.count), authenticated distinct pointers=\(directoryIDs.count), long-name wrappers=\(longNames)")
}
do {try await run()} catch {fputs("FAIL independent verification: \(error)\n",stderr);exit(1)}
