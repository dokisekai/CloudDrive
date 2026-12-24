import Foundation

public struct SMBStorageConfig: Codable, Hashable, Sendable {
    public var host: String             // 主机名或 IP (例如 192.0.2.10 或 nas.local)
    public var share: String            // 共享名 (例如 Data 或 Media)
    public var path: String             // 相对共享根目录的路径 (例如 /documents)
    public var username: String         // 用户名
    public var password: String         // 密码
    public var domain: String?          // 域名或工作组 (可选，例如 WORKGROUP)
    public var port: Int                // 端口 (默认 445)
    
    public var qualifiedProtocol: Bool? // explicit activation only; historical configs stay disabled
    public var cooperatingNamespace: Bool? // dedicated CloudDrive-only writers

    public init(
        host: String,
        share: String,
        path: String = "/",
        username: String = "",
        password: String = "",
        domain: String? = nil,
        port: Int = 445,
        qualifiedProtocol: Bool? = nil, cooperatingNamespace: Bool? = nil
    ) {
        self.host = host
        self.share = share
        self.path = path.isEmpty ? "/" : path
        self.username = username
        self.password = password
        self.domain = domain
        self.port = port
        self.qualifiedProtocol = qualifiedProtocol
        self.cooperatingNamespace = cooperatingNamespace
    }
    
    /// 构造标准 SMB URL (不包含密码以供显示)
    public var displayURL: String {
        return "smb://\(username.isEmpty ? "" : "\(username)@")\(host):\(port)/\(share)"
    }
    
    /// Connection URL contains no password; authentication is passed separately to NetFS.
    public var fullSMBURL: URL? {
        guard !host.isEmpty, (1...65535).contains(port),
              !share.isEmpty, !host.contains("/"), !host.contains("@") else { return nil }
        var c = URLComponents()
        c.scheme = "smb"; c.host = host
        if port != 445 { c.port = port }
        if !username.isEmpty { c.user = username }
        c.path = "/" + share.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return c.url
    }
}
