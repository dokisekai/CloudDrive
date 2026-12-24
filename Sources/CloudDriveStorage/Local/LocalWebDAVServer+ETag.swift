import Foundation
import CloudDriveContracts
import CloudDriveSupport
import Network

extension LocalWebDAVServer {
    /// Strong file revisions hash contents; collection metadata is explicitly weak.
    /// 返回 nil 表示目标不存在。
    func computeETag(for url: URL, isDirectory: Bool) -> String? {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return nil }
        if !isDir.boolValue {
            // A strong file revision must be tied to bytes, not millisecond timestamps.
            return try? NASFileTransaction.revision(url)
        }
        // A directory's own mtime doesn't prove the subtree revision. Advertise
        // weak collection metadata rather than fabricating a strong ETag.
        let attrs = (try? fm.attributesOfItem(atPath: url.path)) ?? [:]
        let date = attrs[.modificationDate] as? Date ?? Date()
        return "W/\"lwd-dir-\(Int64(date.timeIntervalSince1970 * 1000))\""

    }

    /// 校验 If-Match 条件头。
    /// - 无 If-Match：放行（客户端未带版本约束）
    /// - `If-Match: *`：仅要求目标存在
    /// - 具体 ETag 列表：目标当前 ETag 必须命中其一，否则 412
    func ifMatchSatisfied(_ header: String?, for url: URL, isDirectory: Bool) -> Bool {
        guard let header, !header.trimmingCharacters(in: .whitespaces).isEmpty else { return true }
        let trimmed = header.trimmingCharacters(in: .whitespaces)
        let fm = FileManager.default
        if trimmed == "*" {
            return fm.fileExists(atPath: url.path)
        }
        guard let current = computeETag(for: url, isDirectory: isDirectory) else { return false }
        let candidates = trimmed.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        return candidates.contains(current)
    }

    /// 校验 If-None-Match 条件头（用于 createIfAbsent：仅当目标「不满足条件」时才允许写入）。
    /// - 无 If-None-Match：放行（客户端未带「不存在才写」约束）
    /// - `If-None-Match: *`：目标必须不存在才放行；已存在 → 不满足（调用方回 412）
    /// - 具体 ETag 列表：目标当前 ETag 命中其一 → 不满足（调用方回 412）；未命中/不存在 → 放行
    /// 返回 true 表示「条件成立，允许写入」；false 表示「应回 412 Precondition Failed」。
    func ifNoneMatchSatisfied(_ header: String?, for url: URL, isDirectory: Bool) -> Bool {
        guard let header, !header.trimmingCharacters(in: .whitespaces).isEmpty else { return true }
        let trimmed = header.trimmingCharacters(in: .whitespaces)
        let fm = FileManager.default
        if trimmed == "*" {
            // createIfAbsent 核心语义：目标已存在即拒绝（RFC 4918 §9.6.2 的 If-None-Match: *）
            return !fm.fileExists(atPath: url.path)
        }
        guard let current = computeETag(for: url, isDirectory: isDirectory) else { return true }
        let candidates = trimmed.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        // 当前 ETag 命中任一候选 → 条件不成立（目标已是该版本，无需再创建）
        return !candidates.contains(current)
    }

    /// If-Match 不满足时的统一 412 响应
    func sendPreconditionFailed(connection: NWConnection) {
        sendResponse(connection: connection, status: "412 Precondition Failed", headers: ["Content-Length": "0"], body: nil)
    }
}
