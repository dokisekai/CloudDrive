import Foundation
import Darwin
import CryptoKit
import CloudDriveContracts
import CloudDriveSupport

enum ManagedMovePayloadFile {
    static let headroom: Int64 = 32 * 1024 * 1024
    static func canAllocate(size:Int64, available:Int64)->Bool {
        size >= 0 && available >= size && available - size >= headroom
    }
    static func checkDirectory(_ url:URL) throws {
        var info=stat()
        guard url.isFileURL,lstat(url.path,&info)==0, info.st_mode & S_IFMT == S_IFDIR,
              info.st_uid == getuid(),info.st_mode & 0o777 == 0o700 else {
            throw StorageError.fileSystemError("Managed move ciphertext directory is not private")
        }
    }
    static func ensureDirectory(_ url:URL) throws {
        if mkdir(url.path,0o700) != 0 && errno != EEXIST { throw POSIXError(POSIXErrorCode(rawValue:errno) ?? .EIO) }
        try checkDirectory(url)
    }
    static func exists(_ url:URL) throws -> Bool {
        var info=stat()
        if lstat(url.path,&info)==0 {return true}
        if errno==ENOENT{return false}
        throw POSIXError(POSIXErrorCode(rawValue:errno) ?? .EIO)
    }
    static func requireAbsent(_ url:URL) throws {
        guard try !exists(url) else{throw StorageError.fileSystemError("Managed move ciphertext path already exists")}
    }
    static func secureTemporary(_ url:URL) throws {
        let fd=Darwin.open(url.path,O_RDWR|O_NOFOLLOW|O_CLOEXEC)
        guard fd>=0 else {throw POSIXError(POSIXErrorCode(rawValue:errno) ?? .EIO)}
        defer{Darwin.close(fd)}
        var s=stat()
        guard fstat(fd,&s)==0,s.st_mode&S_IFMT==S_IFREG,s.st_uid==getuid(),s.st_nlink==1,
              fchmod(fd,0o600)==0,fsync(fd)==0 else{throw StorageError.fileSystemError("Managed move ciphertext temporary cannot be secured")}
    }
    private static func same(_ a:stat,_ b:stat)->Bool {
        a.st_dev==b.st_dev && a.st_ino==b.st_ino && a.st_size==b.st_size && a.st_mode==b.st_mode &&
        a.st_uid==b.st_uid && a.st_nlink==b.st_nlink &&
        a.st_mtimespec.tv_sec==b.st_mtimespec.tv_sec && a.st_mtimespec.tv_nsec==b.st_mtimespec.tv_nsec &&
        a.st_ctimespec.tv_sec==b.st_ctimespec.tv_sec && a.st_ctimespec.tv_nsec==b.st_ctimespec.tv_nsec
    }
    static func witness(_ url:URL, expectedSize:Int64,expectedSHA:String?=nil) throws -> ManagedMoveCiphertextSnapshot {
        try checkDirectory(url.deletingLastPathComponent())
        var named=stat()
        guard lstat(url.path,&named)==0,named.st_mode&S_IFMT==S_IFREG,named.st_uid==getuid(),
              named.st_mode&0o777==0o600,named.st_nlink==1,named.st_size==expectedSize else {
            throw StorageError.fileSystemError("Managed move ciphertext identity or permissions changed")
        }
        let fd=Darwin.open(url.path,O_RDONLY|O_NOFOLLOW|O_CLOEXEC)
        guard fd>=0 else{throw POSIXError(POSIXErrorCode(rawValue:errno) ?? .EIO)}
        defer{Darwin.close(fd)}
        var before=stat()
        guard fstat(fd,&before)==0,same(named,before) else{throw StorageError.fileSystemError("Managed move ciphertext replaced")}
        let reader=FileHandle(fileDescriptor:fd,closeOnDealloc:false)
        var sha=SHA256(),count:Int64=0
        while true {
            try Task.checkCancellation()
            let data=try reader.read(upToCount:1024*1024) ?? Data()
            if data.isEmpty{break}
            guard Int64(data.count)<=expectedSize-count else {throw StorageError.invalidOperation}
            count+=Int64(data.count);sha.update(data:data)
        }
        let digest=sha.finalize().map{String(format:"%02x",$0)}.joined()
        var after=stat(),finalNamed=stat()
        guard count==expectedSize,expectedSHA==nil || digest==expectedSHA,
              fstat(fd,&after)==0,lstat(url.path,&finalNamed)==0,
              same(before,after),same(after,finalNamed) else {
            throw StorageError.fileSystemError("Managed move ciphertext bytes or identity changed")
        }
        return ManagedMoveCiphertextSnapshot(path:url.standardizedFileURL.path,size:expectedSize,sha256:digest,
            device:Int64(after.st_dev),inode:UInt64(after.st_ino),mtimeSeconds:Int64(after.st_mtimespec.tv_sec),
            mtimeNanoseconds:Int64(after.st_mtimespec.tv_nsec),ctimeSeconds:Int64(after.st_ctimespec.tv_sec),
            ctimeNanoseconds:Int64(after.st_ctimespec.tv_nsec))
    }
    static func publish(_ temp:URL,to target:URL,size:Int64,sha:String) throws -> ManagedMoveCiphertextSnapshot {
        try checkDirectory(target.deletingLastPathComponent())
        guard temp.deletingLastPathComponent().standardizedFileURL == target.deletingLastPathComponent().standardizedFileURL else {
            throw StorageError.invalidOperation
        }
        try requireAbsent(target)
        try secureTemporary(temp)
        _=try witness(temp,expectedSize:size,expectedSHA:sha)
        // Same-volume hardlink makes no-overwrite publication atomic; after
        // removing the uniquely-owned temp, final named inode is witnessed.
        guard Darwin.link(temp.path,target.path)==0 else {throw POSIXError(POSIXErrorCode(rawValue:errno) ?? .EIO)}
        guard Darwin.unlink(temp.path)==0 else{throw StorageError.fileSystemError("Managed move ciphertext publication cleanup incomplete")}
        let fd=Darwin.open(target.deletingLastPathComponent().path,O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC)
        guard fd>=0 else{throw POSIXError(POSIXErrorCode(rawValue:errno) ?? .EIO)}
        defer{Darwin.close(fd)}
        guard fsync(fd)==0 else{throw StorageError.fileSystemError("Managed move payload directory sync failed")}
        return try witness(target,expectedSize:size,expectedSHA:sha)
    }
    static func verify(_ proof:ManagedMoveCiphertextSnapshot)throws->Bool {
        try witness(URL(fileURLWithPath:proof.path),expectedSize:proof.size,expectedSHA:proof.sha256)==proof
    }
    static func release(_ proof:ManagedMoveCiphertextSnapshot)throws {
        var named=stat()
        if lstat(proof.path,&named) != 0 && errno == ENOENT { return }
        guard try verify(proof) else{throw StorageError.fileSystemError("Managed move ciphertext changed; retained")}
        guard Darwin.unlink(proof.path)==0 else{throw POSIXError(POSIXErrorCode(rawValue:errno) ?? .EIO)}
    }
}

public extension CryptomatorFormat {
    static func canAllocateManagedMoveCiphertext(size:Int64,availableBytes:Int64)->Bool {
        ManagedMovePayloadFile.canAllocate(size:size,available:availableBytes)
    }
    static func prepareManagedMoveCiphertextDirectory(root:URL,operationId:String)throws->URL {
        guard UUID(uuidString:operationId) != nil,root.isFileURL else{throw StorageError.invalidOperation}
        try ManagedMovePayloadFile.ensureDirectory(root)
        let operation=root.appendingPathComponent(operationId,isDirectory:true)
        try ManagedMovePayloadFile.ensureDirectory(operation)
        return operation.appendingPathComponent("ciphertext")
    }
    func verifyManagedMoveCiphertextSnapshot(_ proof:ManagedMoveCiphertextSnapshot)throws->Bool {
        try ManagedMovePayloadFile.verify(proof)
    }
    func releaseManagedMoveCiphertextSnapshot(_ proof:ManagedMoveCiphertextSnapshot)throws {
        try ManagedMovePayloadFile.release(proof)
    }
}
