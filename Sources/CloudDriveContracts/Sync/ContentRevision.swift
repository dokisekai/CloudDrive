import Foundation
import CryptoKit

/// Versions the bytes being delivered, distinguishing local edits from their remote baseline.
public enum ContentRevision {
    public static func token(metadata: FileMetadata?, remoteETag: String?, modifiedAt: Date?, size: Int64?) -> String {
        if let metadata, metadata.syncStatus.protectsLocalChanges,
           metadata.syncStatus != .pendingMove && metadata.syncStatus != .pendingDelete,
           metadata.syncStatus != .error || metadata.localModifiedAt.map({ $0 > (metadata.lastSyncTime ?? .distantPast) }) == true || (metadata.localPath != nil && metadata.etag == nil && metadata.remoteETag == nil) {
            return localGenerationToken(metadata: metadata, fallbackModifiedAt: modifiedAt)
        }
        if let etag = metadata?.remoteETag ?? remoteETag ?? metadata?.etag, !etag.isEmpty { return tokenForETag(etag) }
        let time = modifiedAt?.timeIntervalSince1970.bitPattern ?? 0
        return "unverified:\(time):\(size ?? 0)"
    }

    /// An encrypted directory is represented by a stable directory ID and a
    /// namespace entry. Listing timestamps describe observations, not the
    /// identity or revision of that entry. Length framing avoids ambiguity
    /// even when filenames contain delimiters.
    public static func encryptedDirectoryNamespaceToken(stableId: String, parentId: String, name: String) -> String {
        let framed = [stableId, parentId, name].map { "\($0.utf8.count):\($0)" }.joined()
        return "directory:" + digest(framed)
    }

    /// For a versionless ordinary directory, the remote listing timestamp changes
    /// when children change. Keep the original content revision for DELETE and
    /// other operations; carry a separate identity/parent/name proof in the
    /// metadata version for a pure, protected relocation only.
    public static func directDirectoryRelocationProof(stableId: String, parentId: String, name: String) -> Data {
        let framed = [stableId, parentId, name].map { "\($0.utf8.count):\($0)" }.joined()
        return Data(SHA256.hash(data: Data(("direct-directory-relocation-v1:" + framed).utf8)))
    }

    public static func directDirectoryMetadataVersion(proof: Data, presentation: Data) -> Data {
        proof + presentation
    }

    public static func matchesDirectDirectoryRelocationProof(_ metadataVersion: Data, proof: Data) -> Bool {
        proof.count == 32 && metadataVersion.count == 64 && metadataVersion.prefix(32) == proof
    }

    public static func isLegacyUnverifiedDirectoryToken(_ data: Data) -> Bool {
        guard let value = String(data: data, encoding: .utf8) else { return false }
        let parts = value.split(separator: ":", omittingEmptySubsequences: false)
        return parts.count == 3 && parts[0] == "unverified" && UInt64(parts[1]) != nil && parts[2] == "0"
    }

    /// 与 token() 本地分支同公式的 `local:` 代次 token，供版本校验侧重放比对。
    /// 上传成功后 token 基座从 local:<hash> 翻转为 etag:<…>，但 WAL 成功路径不写
    /// sync_change_log（AD-73⑦），fileproviderd 的版本记录停留在创建期 local: 值，
    /// 此后 delete/modify/reparent 携带的 baseVersion 恒过期（-2009 钉死重试）。
    /// 校验侧用本函数重放：系统所据版本 == 当前元数据重放值 → 指向的正是已上传代次。
    public static func localGenerationToken(metadata: FileMetadata, fallbackModifiedAt: Date?) -> String {
        let time = (metadata.localModifiedAt ?? fallbackModifiedAt)?.timeIntervalSince1970.bitPattern ?? 0
        let generation = digest("\(time):\(metadata.size):\(metadata.localPath ?? metadata.fileId)")
        return "local:\(generation)"
    }

    /// Canonical presentation of a strong content validator. Legacy adapters and
    /// persisted metadata may store the opaque value without HTTP quotes.
    /// Never promote a weak, empty, malformed or whitespace-containing tag.
    public static func canonicalStrongETag(_ value: String?) -> String? {
        guard let value, !value.isEmpty, !value.hasPrefix("W/") else { return nil }
        let body: String
        if value.hasPrefix("\"") || value.hasSuffix("\"") {
            guard value.hasPrefix("\""), value.hasSuffix("\""), value.count > 2 else { return nil }
            body = String(value.dropFirst().dropLast())
        } else {
            body = value
        }
        guard !body.isEmpty, !body.contains("\""),
              body.utf8.allSatisfy({ $0 >= 0x21 && $0 <= 0x7e }) else { return nil }
        return "\""+body+"\""
    }

    public static func sameStrongETag(_ lhs: String?, _ rhs: String?) -> Bool {
        guard let a = canonicalStrongETag(lhs), let b = canonicalStrongETag(rhs) else { return false }
        return a.utf8.elementsEqual(b.utf8)
    }

    private static func rawETagToken(_ etag: String) -> String {
        let token = "etag:\(etag)"
        return token.utf8.count <= 128 ? token : "etag-sha256:\(digest(etag))"
    }

    public static func tokenForETag(_ etag: String) -> String {
        rawETagToken(canonicalStrongETag(etag) ?? etag)
    }

    /// Accept the previously published token as well as the canonical token for
    /// the very same strong validator, including historical digested tokens.
    public static func matchesETagToken(_ token: String, etag: String) -> Bool {
        guard let canonical = canonicalStrongETag(etag) else { return false }
        let bare = String(canonical.dropFirst().dropLast())
        return token == rawETagToken(canonical) || (canonicalStrongETag(bare) == canonical && token == rawETagToken(bare))
    }

    public static func sameVersion(_ lhs: Data, _ rhs: Data, observedETags: [String] = []) -> Bool {
        if lhs == rhs { return true }
        guard let a = String(data: lhs, encoding: .utf8),
              let b = String(data: rhs, encoding: .utf8) else { return false }
        if a.hasPrefix("etag:"), b.hasPrefix("etag:") {
            return sameStrongETag(String(a.dropFirst(5)), String(b.dropFirst(5)))
        }
        return observedETags.contains { matchesETagToken(a, etag: $0) && matchesETagToken(b, etag: $0) }
    }

    public static func thumbnailRevisionKey(_ token: String) -> Int64 {
        let prefix = digest("thumbnail-v2:" + token).prefix(16)
        let value = UInt64(prefix, radix: 16) ?? 1
        return Int64(value & UInt64(Int64.max)) | 1
    }

    public static func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
