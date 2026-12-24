import Foundation
import CryptoKit

/// Stable cache naming shared by metadata and content storage; no file mutations.
public enum CachePathLayout {
    /// APFS 单段文件名上限 255 字节；超过 200 字节的密文 ID 确定性折叠为 SHA-256 短名，避免 ENAMETOOLONG。
    private static let maxPathComponentUTF8Length = 200

    public static func directory(vaultId: String?) -> URL {
        guard let vaultId else {
            return CloudDrivePaths.sharedDirectory.appendingPathComponent("Cache", isDirectory: true)
        }
        return CloudDrivePaths.vaultDirectory(for: vaultId)
            .appendingPathComponent("Cache", isDirectory: true)
            .appendingPathComponent("Files", isDirectory: true)
    }

    public static func localPath(fileId: String, cacheDirectory: URL) -> URL {
        var cleanPath = fileId
        if cleanPath.hasPrefix("/") { cleanPath = String(cleanPath.dropFirst()) }
        let components = cleanPath.split(separator: "/", omittingEmptySubsequences: true).map { component -> String in
            if component == "." || component == ".." {
                return "__" + component.utf8.map { String(format: "%02x", $0) }.joined()
            }
            let text = String(component)
            if text.utf8.count > maxPathComponentUTF8Length {
                let digest = SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
                return "__sha256_\(digest)"
            }
            return text
        }
        return cacheDirectory.appendingPathComponent(components.joined(separator: "/"))
    }
}
