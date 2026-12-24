import Foundation

/// Legacy/UI 面向同步状态枚举（带 icon/description/isAvailableOffline 等 UI 属性）。
///
/// ⚠️ 命名映射注记（DEF-011）：本枚举与 `docs/sync-specification.md` §2.2 权威状态机存在命名偏差，
/// 此处钉死映射关系，**不改枚举名以防 API 破坏**。引擎内部权威状态以 sync-spec §2.2 为准；
/// 本枚举仅用于 UI/Contracts 层状态展示与序列化。
///
/// | SyncStatus (本枚举/legacy) | sync-spec §2.2 (权威) | 关系 |
/// |---|---|---|
/// | `.cloudOnly`              | `.cloudOnly`           | 一致 |
/// | `.downloading`            | `.downloading`         | 一致 |
/// | `.synced`                 | `.synced`              | 一致 |
/// | `.conflict`               | `.conflict`            | 一致 |
/// | `.pendingDelete`          | `.pendingDelete`       | 一致 |
/// | `.uploading`              | `.sending`             | 近义（legacy=上传中，spec=网络传输中） |
/// | `.pendingUpload`          | `.localCommitted`      | 近义（legacy=等待上传，spec=本地事务已确认待发送） |
/// | `.localOnly`              | （无直接对应）          | legacy 独有：本地未上传，近似 staging/localCommitted 前态 |
/// | `.error`                  | （无直接对应）          | legacy 独有：UI 错误聚合态 |
/// | `.partialUpload`/`.partialDownload`/`.verifying`/`.locked`/`.pendingMove`/`.temporary` | （无直接对应） | legacy 独有 UI 细分态 |
/// | （无）                    | `.staging`/`.localCommitted`/`.sending`/`.retryWait`/`.deleted`/`.evicted` | spec v2 权威态，本枚举未覆盖（引擎内由 sync_items.sync_status 列承载） |
public enum SyncStatus: String, Codable, Sendable {
    case localOnly          // 仅在本地（未上传）
    case cloudOnly          // 仅在云端（未下载）
    case synced             // 已同步（本地和云端一致）
    case uploading          // 上传中
    case downloading        // 下载中
    case conflict           // 冲突（本地和云端都有修改）
    case pendingUpload      // 等待上传（离线时创建）
    case pendingDelete      // 等待删除（离线时删除）
    case error              // 同步错误
    case partialUpload      // 大文件部分上传完成
    case partialDownload    // 大文件部分下载完成
    case verifying          // 正在校验文件完整性
    case locked             // 文件被其他进程锁定
    case pendingMove        // 离线时移动/重命名，等待同步
    case temporary          // 临时文件，等待确认或清理
    
    /// 是否可以离线访问
    public var isAvailableOffline: Bool {
        switch self {
        case .localOnly, .synced, .uploading, .pendingUpload, .conflict, .partialUpload, .verifying, .locked, .pendingMove, .temporary:
            return true
        case .cloudOnly, .downloading, .pendingDelete, .error, .partialDownload:
            return false
        }
    }
    
    /// 是否需要同步
    public var needsSync: Bool {
        switch self {
        case .pendingUpload, .pendingDelete, .conflict, .pendingMove, .partialUpload, .partialDownload, .error:
            return true
        default:
            return false
        }
    }
    
    /// 同步优先级
    public var syncPriority: Int {
        switch self {
        case .conflict, .pendingDelete, .error:
            return 5  // 高优先级
        case .pendingUpload, .pendingMove, .partialUpload:
            return 3  // 中优先级
        case .cloudOnly, .partialDownload:
            return 2  // 低优先级
        case .temporary:
            return 1  // 后台优先级
        default:
            return 0  // 无需同步
        }
    }
    
    /// 状态图标
    public var icon: String {
        switch self {
        case .localOnly:
            return "arrow.up.circle"
        case .cloudOnly:
            return "icloud.and.arrow.down"
        case .synced:
            return "checkmark.icloud"
        case .uploading:
            return "arrow.up.circle.fill"
        case .downloading:
            return "arrow.down.circle.fill"
        case .conflict:
            return "exclamationmark.triangle"
        case .pendingUpload:
            return "clock.arrow.circlepath"
        case .pendingDelete:
            return "trash.circle"
        case .error:
            return "xmark.icloud"
        case .partialUpload:
            return "arrow.up.circle.badge.clock"
        case .partialDownload:
            return "arrow.down.circle.badge.clock"
        case .verifying:
            return "checkmark.seal"
        case .locked:
            return "lock.circle"
        case .pendingMove:
            return "folder.badge.gearshape"
        case .temporary:
            return "clock.badge.questionmark"
        }
    }
    
    /// 状态描述
    public var description: String {
        switch self {
        case .localOnly:
            return "仅本地"
        case .cloudOnly:
            return "仅云端"
        case .synced:
            return "已同步"
        case .uploading:
            return "上传中"
        case .downloading:
            return "下载中"
        case .conflict:
            return "冲突"
        case .pendingUpload:
            return "等待上传"
        case .pendingDelete:
            return "等待删除"
        case .error:
            return "同步错误"
        case .partialUpload:
            return "部分上传"
        case .partialDownload:
            return "部分下载"
        case .verifying:
            return "校验中"
        case .locked:
            return "锁定中"
        case .pendingMove:
            return "等待移动"
        case .temporary:
            return "临时状态"
        }
    }
}
