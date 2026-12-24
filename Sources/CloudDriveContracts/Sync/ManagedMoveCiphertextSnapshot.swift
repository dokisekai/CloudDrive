import Foundation

/// Immutable operation-owned local ciphertext. Its path and stat witness are
/// persisted by the move journal, never transmitted in an external marker.
public struct ManagedMoveCiphertextSnapshot: Codable, Equatable, Sendable {
    public let path:String
    public let size:Int64
    public let sha256:String
    public let device:Int64
    public let inode:UInt64
    public let mtimeSeconds:Int64
    public let mtimeNanoseconds:Int64
    public let ctimeSeconds:Int64
    public let ctimeNanoseconds:Int64
    public init(path:String,size:Int64,sha256:String,device:Int64,inode:UInt64,mtimeSeconds:Int64,mtimeNanoseconds:Int64,ctimeSeconds:Int64,ctimeNanoseconds:Int64) {
        self.path=path;self.size=size;self.sha256=sha256;self.device=device;self.inode=inode
        self.mtimeSeconds=mtimeSeconds;self.mtimeNanoseconds=mtimeNanoseconds
        self.ctimeSeconds=ctimeSeconds;self.ctimeNanoseconds=ctimeNanoseconds
    }
}
