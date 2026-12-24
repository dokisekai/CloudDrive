import Foundation
import Darwin
import CloudDriveContracts

/// NFS driver for an existing macOS NFS mount. It never mounts as root, starts
/// services, or treats an ordinary local directory as a connected NFS export.
public final class NFSStorageClient: MountedStorageClient {
    public let mountPoint: String
    public let export: String

    public init(mountPoint: String, export: String, path: String = "", managedWrites: Bool = false) {
        self.mountPoint = mountPoint
        self.export = export
        super.init(subpath: path, managedWrites: managedWrites)
    }

    public override func ensureMounted() throws -> String {
        guard mountPoint.hasPrefix("/"), !export.isEmpty else { throw StorageError.invalidOperation }
        let root = URL(fileURLWithPath: mountPoint).standardizedFileURL
        guard root.resolvingSymlinksInPath().path == root.path else { throw StorageError.permissionDenied }
        var entries: UnsafeMutablePointer<statfs>?
        let count = getmntinfo(&entries, MNT_NOWAIT)
        guard count > 0, let entries else { throw StorageError.notConfigured }
        for i in 0..<Int(count) {
            var info = entries[i]
            let kind = withUnsafeBytes(of: &info.f_fstypename) { String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self) }
            let source = withUnsafeBytes(of: &info.f_mntfromname) { String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self) }
            let mountedAt = withUnsafeBytes(of: &info.f_mntonname) { String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self) }
            if kind == "nfs", source == export, URL(fileURLWithPath: mountedAt).standardizedFileURL.path == root.path { return root.path }
        }
        throw StorageError.notConfigured
    }
}
