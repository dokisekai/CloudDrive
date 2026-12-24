import Foundation

/// 加密保险库远端条目策略（由 `CloudDriveVaultFormat` 实现，供同步/对账层通过协议消费）。
///
/// 该契约作为 sidecar 判定规则的唯一真源边界，避免上层同步引擎复制
/// `.c9r` / `.c9s` / macOS 元文件过滤逻辑。
public protocol VaultEntryPolicy: AnyObject {
    /// 判断远端目录成员名是否为应在对账中跳过的元数据或 sidecar 条目。
    func isSidecarName(_ name: String) -> Bool
}
