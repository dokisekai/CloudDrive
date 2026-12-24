import Foundation

public enum StorageConfiguration: Codable, Hashable, Sendable {
    case webdav(WebDAVStorageConfig)
    case s3(S3StorageConfig)
    case smb(SMBStorageConfig)
    case ftp(FTPStorageConfig)
    case nfs(NFSStorageConfig)
    case pan123(Pan123StorageConfig)
    case local(LocalStorageConfig)
    case baidupan(BaiduPanStorageConfig)
    
    public var type: StorageType {
        switch self {
        case .webdav: return .webdav
        case .s3: return .s3
        case .smb: return .smb
        case .ftp: return .ftp
        case .nfs: return .nfs
        case .pan123: return .pan123
        case .local: return .local
        case .baidupan: return .baidupan
        }
    }
    
    public var summaryDescription: String {
        switch self {
        case .webdav(let cfg):
            return "WebDAV (\(cfg.baseURL))"
        case .s3(let cfg):
            return "S3 [\(cfg.bucket)] (\(cfg.endpoint))"
        case .smb(let cfg):
            return "SMB [\(cfg.share)] (\(cfg.host))"
        case .ftp(let cfg):
            return "\(cfg.useTLS ? "FTPS" : "FTP") (\(cfg.host):\(cfg.port))"
        case .nfs(let cfg): return "NFS [\(cfg.export)] (\(cfg.host):\(cfg.port))"
        case .pan123(let cfg):
            let rootDesc = cfg.rootFolderID == 0 ? "root" : "ID:\(cfg.rootFolderID)"
            return "123 Cloud Drive (\(rootDesc))"
        case .local(let cfg):
            return "Local (\(cfg.path))"
        case .baidupan(let cfg):
            return "Baidu Netdisk (/apps/\(cfg.appFolderName))"
        }
    }
    
    public var url: URL? {
        switch self {
        case .webdav(let cfg): return URL(string: cfg.baseURL)
        case .s3(let cfg): return URL(string: cfg.endpoint)
        case .smb(let cfg): return cfg.fullSMBURL
        case .ftp(let cfg): return URL(string: "\(cfg.scheme)://\(cfg.host):\(cfg.port)")
        case .nfs(let cfg): return URL(string: "nfs://\(cfg.host):\(cfg.port)")
        case .pan123: return URL(string: "https://open-api.123pan.com")
        case .local(let cfg): return URL(fileURLWithPath: cfg.path)
        case .baidupan: return URL(string: "https://pan.baidu.com")
        }
    }
    
    public var username: String? {
        switch self {
        case .webdav(let cfg): return cfg.username
        case .s3(let cfg): return cfg.accessKey
        case .smb(let cfg): return cfg.username
        case .ftp(let cfg): return cfg.username
        case .nfs: return nil
        case .pan123(let cfg): return cfg.clientID.isEmpty ? nil : cfg.clientID
        case .local: return nil
        case .baidupan(let cfg): return cfg.appKey.isEmpty ? nil : cfg.appKey
        }
    }
}

extension StorageConfiguration {
    public var secret: String? {
        switch self {
        case .webdav(let c): return c.password
        case .s3(let c): return c.secretKey
        case .smb(let c): return c.password
        case .ftp(let c): return c.password
        case .nfs: return nil
        case .pan123(let c):
            if !c.clientSecret.isEmpty { return c.clientSecret }
            if let token = c.accessToken, !token.isEmpty { return token }
            return ""
        case .local: return nil
        case .baidupan(let c):
            if !c.clientSecret.isEmpty { return c.clientSecret }
            if !c.refreshToken.isEmpty { return c.refreshToken }
            return ""
        }
    }

    /// 脱敏 = `replacingSecret("")`；本函数为唯一秘密变换入口，所有分支必须对称清理全部秘密字段。
    /// （DEF-006 / AD-14 R-1 方案 C 范式：baidupan 分支全字段对称清理 + getter 回退优先级对称回填）
    public func replacingSecret(_ secret: String) -> StorageConfiguration {
        switch self {
        case .webdav(var c): c.password = secret; return .webdav(c)
        case .s3(var c): c.secretKey = secret; return .s3(c)
        case .smb(var c): c.password = secret; return .smb(c)
        case .ftp(var c): c.password = secret; return .ftp(c)
        case .nfs: return self
        case .pan123(var c):
            // DEF-091：全字段对称清理/回填（AD-14 方案 C 范式统一，对齐 baidupan 分支 L107-124）。
            // secret getter（L76-79）回退优先级为 clientSecret → accessToken → ""，故非空回填
            // 分支必须与之对称。字段类型（Pan123StorageConfig）：clientSecret 为 String
            // （非 Optional）→ 清理置 ""；accessToken 为 String?（Optional）→ 清理置 nil。
            if secret.isEmpty {
                c.clientSecret = ""
                c.accessToken = nil
            } else if !c.clientSecret.isEmpty {
                c.clientSecret = secret
            } else if let token = c.accessToken, !token.isEmpty {
                c.accessToken = secret
            } else {
                c.clientSecret = secret
            }
            return .pan123(c)
        case .local: return self
        case .baidupan(var c):
            // DEF-006：全字段对称清理/回填。secret getter（L81-84）回退优先级为
            // clientSecret → refreshToken → ""，故非空回填分支必须与之对称。
            // 字段类型（BaiduPanStorageConfig）：clientSecret/refreshToken/accessToken 为
            // String（非 Optional）→ 清理置 ""；expiresAt 为 Date?（Optional）→ 清理置 nil。
            if secret.isEmpty {
                c.clientSecret = ""
                c.refreshToken = ""
                c.accessToken = ""
                c.expiresAt = nil
            } else if !c.clientSecret.isEmpty {
                c.clientSecret = secret
            } else if !c.refreshToken.isEmpty {
                c.refreshToken = secret
            } else {
                c.clientSecret = secret
            }
            return .baidupan(c)
        }
    }

    public var withoutSecrets: StorageConfiguration { replacingSecret("") }

    public var isExplicitlyQualified: Bool {
        switch self {
        case .webdav: return true
        case .s3(let c): return c.qualifiedProtocol == true
        case .smb(let c): return c.qualifiedProtocol == true && c.cooperatingNamespace == true
        case .ftp(let c): return c.qualifiedProtocol == true && c.cooperatingNamespace == true && c.implicitTLS != true
        case .nfs(let c): return c.qualifiedProtocol == true && c.cooperatingNamespace == true && c.version == 3
        default: return false
        }
    }

    /// Release gate is independent of protocol implementation and existing configuration.
    public var isEnabled: Bool { type.isAvailable && isExplicitlyQualified }
}
