import Foundation

/// NFS AUTH_SYS connection parameters. No vendor or OS mount is required.
/// UID/GID are the server-authorized identity; no password is stored.
public struct NFSStorageConfig: Codable, Hashable, Sendable {
    public var host: String
    public var export: String
    public var path: String
    public var version: Int32
    public var port: Int32
    public var mountPort: Int32
    public var uid: UInt32
    public var gid: UInt32
    public var qualifiedProtocol: Bool?
    public var cooperatingNamespace: Bool?
    public init(host: String, export: String, path: String = "/", version: Int32 = 3,
                port: Int32 = 2049, mountPort: Int32 = 0, uid: UInt32, gid: UInt32,
                qualifiedProtocol: Bool? = nil, cooperatingNamespace: Bool? = nil) {
        self.host = host; self.export = export; self.path = path; self.version = version
        self.port = port; self.mountPort = mountPort; self.uid = uid; self.gid = gid
        self.qualifiedProtocol = qualifiedProtocol; self.cooperatingNamespace = cooperatingNamespace
    }
}
