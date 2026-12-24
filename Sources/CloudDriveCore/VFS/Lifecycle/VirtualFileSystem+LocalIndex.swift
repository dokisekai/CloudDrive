import Foundation
import CryptomatorCryptoLib

extension VirtualFileSystem {
    /// Acceptance paths need the persistent identity before either sync track is
    /// written. Unlike the best-effort repair API below, this variant fails closed.
    @discardableResult
    public func registerOfflineFile(id: String, name: String, parentId: String, size: Int64,
                                    remotePath: String, modifiedAt: Date? = nil) throws -> String {
        try database.insertFile(
            id: id,
            name: name,
            parentId: parentId,
            size: size,
            encryptedName: name,
            remotePath: remotePath,
            modifiedAt: modifiedAt
        )
        return try database.stableItemIdentifier(for: id)
    }

    public func recordOfflineFile(id: String, name: String, parentId: String, size: Int64,
                                  remotePath: String, modifiedAt: Date? = nil) {
        // DEF-112: 远端为准自愈——离线登记失败→下次枚举补登，不影响远端语义（§6.2(b) 组5 写入记录）
        try? registerOfflineFile(id: id, name: name, parentId: parentId, size: size,
                                 remotePath: remotePath, modifiedAt: modifiedAt)
    }

    public func recordOfflineDirectory(id: String, name: String, parentId: String, remotePath: String) {
        // DEF-112: 远端为准自愈——离线登记失败→下次枚举补登，不影响远端语义（§6.2(b) 组5 写入记录）
        try? database.insertDirectory(
            id: id,
            name: name,
            parentId: parentId,
            encryptedId: name,
            remotePath: remotePath
        )
    }

    public func deleteFromLocalDatabaseOnly(itemId: String) {
        // DEF-112: 远端为准自愈——存在性判定失败 nil→兜底按 id 删；保留 try? 因签名变更爆炸半径过大（§6.2(b) 组7 存在性）
        if let f = try? database.getFile(id: itemId) {
            // DEF-112: 远端为准自愈——本地清理失败→stale 行留存→下次枚举对账（§6.2(b) 组4 删除清理）
            try? database.deleteFile(id: f.id)
        }
        // DEF-112: 远端为准自愈——存在性判定失败 nil→兜底按 id 删（§6.2(b) 组7 存在性）
        if let d = try? database.getDirectory(id: itemId) {
            // DEF-112: 远端为准自愈——本地清理失败→stale 行留存→下次枚举对账（§6.2(b) 组4 删除清理）
            try? database.deleteDirectory(id: d.id)
        }
        // DEF-112: 远端为准自愈——兜底按原 id 删，失败→stale 行留存→下次枚举对账（§6.2(b) 组4 删除清理）
        try? database.deleteFile(id: itemId)
        // DEF-112: 远端为准自愈——兜底按原 id 删，失败→stale 行留存→下次枚举对账（§6.2(b) 组4 删除清理）
        try? database.deleteDirectory(id: itemId)
    }

    func insertItemIntoDatabase(_ item: VirtualFileItem) {
        if item.isDirectory {
            // DEF-112: 远端为准自愈——本地登记失败→下次枚举对账补登，不影响远端语义（§6.2(b) 组5 写入记录）
            try? database.insertDirectory(id: item.id, name: item.name, parentId: item.parentId, encryptedId: item.name, remotePath: item.remotePath ?? "")
        } else {
            // DEF-112: 远端为准自愈——本地登记失败→下次枚举对账补登，不影响远端语义（§6.2(b) 组5 写入记录）
            try? database.insertFile(id: item.id, name: item.name, parentId: item.parentId, size: item.size, encryptedName: item.name, remotePath: item.remotePath ?? "")
        }
    }
}
