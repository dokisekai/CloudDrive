import Foundation

/// 内置文件管理器的只读诊断快照（用于在 UI 中核对加解密与路径映射）。
///
/// 安全红线：仅暴露路径/格式/缓存/同步元数据，严禁包含主密钥、token 或解密口令。
public struct VaultFileDiagnostic: Sendable, Equatable, Identifiable {
    public var id: String { fileId }

    public let fileId: String
    public let displayName: String
    public let isDirectory: Bool
    public let isEncryptedVault: Bool
    public let cleartextPath: String
    public let remoteCipherPath: String?
    public let isShortenedName: Bool
    public let isCachedLocally: Bool
    public let size: Int64
    public let etag: String?
    public let syncStatus: SyncStatus
    public let lastErrorMessage: String?

    public init(
        fileId: String,
        displayName: String,
        isDirectory: Bool,
        isEncryptedVault: Bool,
        cleartextPath: String,
        remoteCipherPath: String?,
        isShortenedName: Bool,
        isCachedLocally: Bool,
        size: Int64,
        etag: String?,
        syncStatus: SyncStatus,
        lastErrorMessage: String? = nil
    ) {
        self.fileId = fileId
        self.displayName = displayName
        self.isDirectory = isDirectory
        self.isEncryptedVault = isEncryptedVault
        self.cleartextPath = cleartextPath
        self.remoteCipherPath = remoteCipherPath
        self.isShortenedName = isShortenedName
        self.isCachedLocally = isCachedLocally
        self.size = size
        self.etag = etag
        self.syncStatus = syncStatus
        self.lastErrorMessage = lastErrorMessage
    }
}
