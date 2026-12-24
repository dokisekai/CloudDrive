import Foundation
import CryptomatorCryptoLib
import CloudDriveSystem

extension VirtualFileSystem {
    public func lock() {
        // DEF-242: print→Logger 收口；info 级记录锁定入口（无敏感参数）
        logInfo(.system, "🔒 [VFS] Locking vault...")
        
        let lockingVaultId = currentVaultId
        
        // 从密钥链删除主密钥（失败留痕 logWarning，不 rethrow、不阻断后续 cryptomatorFormat=nil 内存释放——DEF-063）
        // 注：当前 storeMasterKey 为 no-op，deleteMasterKey 仅清遗留 Keychain legacy blob；上游
        // CredentialStore.swift:196 双重 try? 使 catch 当前永不触发，本处前向兼容——上游修复后自动激活。
        if let vaultId = currentVaultId {
            do {
                try CredentialStore.shared.deleteMasterKey(forVault: vaultId)
            } catch {
                logWarning(.system, "⚠️ [VFS] Failed to delete legacy masterkey from Keychain (vaultId=\(vaultId)): \(error.localizedDescription) — in-memory key still released by cryptomatorFormat=nil")
            }
            currentVaultId = nil
        }
        
        // 清理活跃原生进度，防止 Finder 出现残留悬挂圆环
        // Retire only this vault's attempts; each attempt owns its own folder
        // aggregates. Locking an empty VFS must not clear other vaults.
        if let lockingVaultId { FileProgressPublisher.shared.cancelTransfers(for: lockingVaultId) }
        
        // 清除激活的加密格式与主密钥（内存态死状态已移除，主密钥随 cryptomatorFormat 释放）
        cryptomatorFormat = nil
        syncManager.vaultEntryPolicy = nil
        isEncryptedVault = false
        isDirectMappingVault = false
        activeProvider = nil
        // DEF-242: print→Logger 收口；info 级确认主密钥已清除（仅状态描述，不输出密钥材料）
        logInfo(.system, "✅ [VFS] Master key cleared")
        
        // 关闭数据库（通过deinit自动调用，但显式调用更安全）
        database = VFSDatabase()
        // DEF-242: print→Logger 收口；info 级确认数据库已重置（无敏感参数）
        logInfo(.system, "✅ [VFS] Database reset")
    }
}
