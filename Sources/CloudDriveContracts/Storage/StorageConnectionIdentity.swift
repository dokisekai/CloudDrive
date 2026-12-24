import Foundation

public extension StorageConfiguration {
    var connectionIdentity: String {
        func join(_ values: [String]) -> String { values.map { "\($0.utf8.count):\($0)" }.joined(separator: "|") }
        func path(_ value: String) -> String { value.split(separator: "/").joined(separator: "/") }
        func host(_ value: String) -> String { value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        func endpoint(_ value: String) -> String {
            let raw = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard var c = URLComponents(string: raw) else { return raw }
            c.scheme = c.scheme?.lowercased(); c.host = c.host?.lowercased()
            if (c.scheme == "https" && c.port == 443) || (c.scheme == "http" && c.port == 80) { c.port = nil }
            while c.percentEncodedPath.hasSuffix("/") { c.percentEncodedPath.removeLast() }
            // Passwords are never part of an identity or diagnostic.
            c.user = nil; c.password = nil
            return c.string ?? raw
        }
        switch self {
        case .webdav(let c): return join(["webdav", endpoint(c.baseURL), c.username])
        case .s3(let c): return join(["s3", endpoint(c.endpoint), c.bucket, c.accessKey, c.region, c.rootPrefix.trimmingCharacters(in: CharacterSet(charactersIn: "/")), String(c.usePathStyle)])
        case .smb(let c): return join(["smb", host(c.host), String(c.port), c.share, path(c.path), c.domain ?? "", c.username])
        case .ftp(let c): return join([c.useTLS ? "ftps" : "ftp", host(c.host), String(c.port), path(c.path), c.username, String(c.implicitTLS == true)])
        case .nfs(let c): return join(["nfs", host(c.host), String(c.port), String(c.mountPort), c.export, path(c.path), String(c.version), String(c.uid), String(c.gid)])
        case .baidupan(let c): return join(["baidupan", c.appID, c.appKey, c.appFolderName])
        case .pan123(let c): return join(["pan123", c.clientID, String(c.rootFolderID)])
        case .local(let c): return join(["local", c.path])
        }
    }
}

public extension StorageConfiguration {
    /// Cooperating leases are scoped to a dedicated tree, not to credentials.
    /// Reject overlapping roots on the same known transport/share/export.
    /// Cross-protocol aliases or different DNS names cannot be inferred safely.
    func overlapsCooperatingNamespace(with other: StorageConfiguration) -> Bool {
        func host(_ s: String) -> String { s.trimmingCharacters(in:.whitespacesAndNewlines).lowercased() }
        func overlap(_ lhs: String, _ rhs: String, folded: Bool = false) -> Bool {
            let a=(folded ? lhs.lowercased() : lhs).split(separator:"/")
            let b=(folded ? rhs.lowercased() : rhs).split(separator:"/")
            return a.starts(with:b) || b.starts(with:a)
        }
        switch (self, other) {
        case (.smb(let a), .smb(let b)):
            return host(a.host)==host(b.host) && a.port==b.port && a.share.lowercased()==b.share.lowercased() && overlap(a.path,b.path,folded:true)
        case (.ftp(let a), .ftp(let b)):
            return host(a.host)==host(b.host) && a.port==b.port && overlap(a.path,b.path)
        case (.nfs(let a), .nfs(let b)):
            return host(a.host)==host(b.host) && a.port==b.port && overlap(a.export+"/"+a.path,b.export+"/"+b.path)
        default: return false
        }
    }
}
