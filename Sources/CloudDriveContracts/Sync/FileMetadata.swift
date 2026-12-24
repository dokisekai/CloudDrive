import Foundation

public struct FileMetadata: Codable, Equatable {
    public let fileId: String
    public let name: String
    public let parentId: String
    public let isDirectory: Bool
    public var syncStatus: SyncStatus
    public var localPath: String?
    public var remotePath: String?
    public var size: Int64
    public var localModifiedAt: Date?
    public var remoteModifiedAt: Date?
    public var etag: String?
    /// Latest revision observed from a remote listing; etag remains the local-byte baseline.
    public var remoteETag: String?
    public var downloadProgress: Double  // 下载进度字段 (0.0 到 1.0)
    public var uploadProgress: Double    // 上传进度字段 (0.0 到 1.0)
    public var transferSpeed: Int64      // 瞬时传输速度 (字节/秒)
    public var lastSyncTime: Date?       // 最后成功同步时间
    
    public init(
        fileId: String,
        name: String,
        parentId: String,
        isDirectory: Bool,
        syncStatus: SyncStatus,
        localPath: String? = nil,
        remotePath: String? = nil,
        size: Int64 = 0,
        localModifiedAt: Date? = nil,
        remoteModifiedAt: Date? = nil,
        etag: String? = nil,
        remoteETag: String? = nil,
        downloadProgress: Double = 0.0,
        uploadProgress: Double = 0.0,
        transferSpeed: Int64 = 0,
        lastSyncTime: Date? = nil
    ) {
        self.fileId = fileId
        self.name = name
        self.parentId = parentId
        self.isDirectory = isDirectory
        self.syncStatus = syncStatus
        self.localPath = localPath
        self.remotePath = remotePath
        self.size = size
        self.localModifiedAt = localModifiedAt
        self.remoteModifiedAt = remoteModifiedAt
        self.etag = etag
        self.remoteETag = remoteETag
        self.downloadProgress = downloadProgress
        self.uploadProgress = uploadProgress
        self.transferSpeed = transferSpeed
        self.lastSyncTime = lastSyncTime
    }
    
    /// ⚠️ 启发式冲突检测（DEF-007 偏差注记）。
    ///
    /// 本方法基于 `lastSyncTime` 时间戳启发式判定双向修改（本地与远端均在上次同步后被修改），
    /// **仅用于状态检测/UI 提示辅助**，不参与同步引擎的权威冲突裁决。
    ///
    /// 同步引擎的权威冲突裁决以 **ETag / HTTP 412 Precondition Failed** 为唯一依据
    /// （见 `docs/sync-specification.md` §4.2 冲突检测与分叉算法）：当 SyncWorker 收到 412 时
    /// 触发 `SyncConflictResolver` 下载远端新版本并自动分叉本地副本，绝不静默覆盖。
    /// 时间戳启发式无法感知 ETag 竞争与在途上传，不得作为裁决源。
    ///
    /// 当前唯一调用点：`SyncService.detectSyncStatus`（状态检测门面，非权威裁决路径）。
    public func hasConflict() -> Bool {
        guard let localMod = localModifiedAt,
              let remoteMod = remoteModifiedAt,
              let syncTime = lastSyncTime else {
            return false
        }
        // 本地和远程都在上次同步后被修改过 → 启发式判定疑似冲突（非权威，仅供 UI 提示）
        return localMod > syncTime && remoteMod > syncTime
    }
    
    /// 计算属性：是否有同步冲突（启发式，见 `hasConflict()` 偏差注记；非权威裁决）
    public var hasSyncConflict: Bool {
        return hasConflict()
    }
}
