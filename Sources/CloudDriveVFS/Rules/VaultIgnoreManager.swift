//
//  VaultIgnoreManager.swift
//  CloudDriveVFS
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  加密库级别 .clouddriveignore 规则持久化与同步管理器
//  （脱离 CloudDrive 软件，使用官方 Cryptomator 解密挂载仍可直接读取与编辑）
//

import Foundation
import CloudDriveContracts
import CloudDriveSupport
import CloudDrivePersistence
import CloudDriveSystem
import CloudDriveSync

public final class VaultIgnoreManager {
    public static let shared = VaultIgnoreManager()
    
    /// 加密库内隐藏规则文件名
    public static let ignoreFileName = ".clouddriveignore"
    
    private let engine = IgnoreRuleEngine.shared
    
    private init() {}
    
    /// 加密库解锁后异步调用：从加密库根目录加载专属忽略规则
    public func loadIgnoreRules(vaultId: String, vfs: (any VaultIgnoreVFSDelegate)? = nil) async {
        // 1. 先加载该库的访达手动排除列表
        engine.loadUserExclusions(vaultId: vaultId)
        
        // 2. 优先从加密库本地数据库中极速加载忽略规则（离线即刻生效）
        let db = VFSDatabase(vaultId: vaultId)
        do {
            if let cachedRules = try db.getIgnoreRules(), !cachedRules.isEmpty {
                engine.setVaultRules(vaultId: vaultId, content: cachedRules)
                Logger.shared.info(.sync, "Vault \(vaultId): Loaded ignore rules from vault database")
            }
        } catch {
            // DEF-110（AD-21 ②）：门面已改 throws，此处 do/catch 捕获后记录可见日志，
            // 不阻断后续远端 .clouddriveignore 下载链兜底（既有逻辑保留）。
            Logger.shared.warning(.sync, "Vault \(vaultId): Failed to load cached ignore rules from vault database: \(error.localizedDescription)")
        }
        
        guard let vfs = vfs else { return }
        
        do {
            // 列出根目录寻找 .clouddriveignore
            let rootItems = try await vfs.listDirectoryFromWebDAVAsync(directoryId: "ROOT")
            if let ignoreItem = rootItems.first(where: { $0.name == Self.ignoreFileName }) {
                let tempURL = FileManager.default.temporaryDirectory
                    .appendingPathComponent("ignore_\(UUID().uuidString).txt")
                // DEF-083: defer 清理防泄漏（download/decode 任一抛错均释放临时文件，原手动 removeItem 在抛错路径被跳过致泄漏）
                defer { try? FileManager.default.removeItem(at: tempURL) }
                
                guard let path = ignoreItem.remotePath, !path.isEmpty else { throw VFSError.fileNotFound }
                _ = try await vfs.downloadConflictContent(fileId: ignoreItem.id, remotePath: path, to: tempURL)
                let content = try String(contentsOf: tempURL, encoding: .utf8)
                
                engine.setVaultRules(vaultId: vaultId, content: content)
                // DEF-113：原 try? 吞错点（DEF-112 登记的 fail-open 行为）已升级——
                // 此处为 load 路径的远端规则 db 缓存落库，内存引擎已于上一行更新，
                // throws 透传需 loadIgnoreRules→throws + 改 scope-out 调用方
                // （FileProviderExtension+VaultSession.swift，不在本任务列出文件内）且会致
                // vault 解锁因缓存写失败而 fail-closed 回归；按范围锁定止于边界，
                // 改 Logger.error 消除静默吞错（不阻断解锁，db 缓存下轮加载自愈）。
                do {
                    try db.setIgnoreRules(content)
                } catch {
                    Logger.shared.error(.sync, "Vault \(vaultId): DEF-113 Remote ignore-rule cache persistence failed (fail-open: in-memory engine updated; DB cache write failed; unlock continues): \(error.localizedDescription)")
                }
                Logger.shared.info(.sync, "Vault \(vaultId): Successfully loaded .clouddriveignore (\(content.components(separatedBy: .newlines).count) lines) and updated vault database")
            } else {
                // 首次未找到规则文件，创建默认模板并上传至加密库根目录
                await createDefaultIgnoreFileIfNeeded(vaultId: vaultId, vfs: vfs)
            }
        } catch {
            Logger.shared.warning(.sync, "Vault \(vaultId): Failed to load .clouddriveignore: \(error.localizedDescription)")
        }
    }
    
    /// 保存并加密同步规则到该 Vault 根目录及库数据库中
    public func saveIgnoreRules(vaultId: String, vfs: any VaultIgnoreVFSDelegate, content: String) async throws {
        // DEF-083: 临时名改 UUID（同 loadIgnoreRules :52 范式）防并发两次保存共享固定路径 upload_.clouddriveignore 交叠错位
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("upload_\(UUID().uuidString).txt")
        // DEF-083: defer 清理防泄漏（write/upload 任一抛错均释放临时文件，原手动 removeItem 在抛错路径被跳过致泄漏）
        defer { try? FileManager.default.removeItem(at: tempURL) }
        try content.write(to: tempURL, atomically: true, encoding: .utf8)
        
        // 上传到根目录（若已有则覆盖/新版本）
        _ = try await vfs.uploadFile(localURL: tempURL, name: Self.ignoreFileName, parentId: "ROOT")
        
        // 更新内存规则引擎与加密库本地数据库
        // DEF-180：回灌用非发射变体（emitting:false），与下方显式 notify 协调防双触发
        // （对齐 FPExt:283-290 vault 分支先例；DEF-179 global 分支 emitting:false 同族语义）。
        engine.applyVaultRulesNonEmitting(vaultId: vaultId, content: content)
        let db = VFSDatabase(vaultId: vaultId)
        // DEF-113：原 try? 吞错点（DEF-112 登记的 fail-open 行为）已升级为 throws 透传——
        // saveIgnoreRules 已是 async throws，db 持久化失败向上透传由调用方处置。
        try db.setIgnoreRules(content)
        // DEF-180：保存成功后显式引擎重载——直写 vfs.uploadFile(ROOT) 路径原不经
        // notifyIgnoreRulesChanged，FP 入队闸门+WAL 重评估以陈旧规则评估直至他事件/重启。
        SyncManager.forVault(vaultId).notifyIgnoreRulesChanged(vaultId: vaultId)
        Logger.shared.info(.sync, "Vault \(vaultId): Saved and encrypted .clouddriveignore to vault and database")
    }
    
    /// 默认的 .clouddriveignore 模板
    public static let defaultContent = """
    # CloudDrive Vault Ignore Rules
    # 语法完全兼容 .gitignore 标准
    # 此文件存储在加密库内部根目录下，并由客户端自动端到端加密
    # 脱离 CloudDrive 软件，使用官方 Cryptomator 客户端挂载后，此文件依然在根目录可见并可修改！

    # === 编译产物与构建缓存 ===
    target/
    build/
    out/
    dist/
    .gradle/

    # === 依赖项缓存 ===
    node_modules/
    .pnpm-store/
    __pycache__/
    *.pyc
    .venv/
    venv/

    # === IDE 配置与临时文件 ===
    .idea/
    .vscode/
    DerivedData/
    *.tmp
    *.log
    .cache/

    # === 反向放行示例 (以 ! 开头表示绝不忽略) ===
    # !important.log
    """

    // MARK: - REQ001-D.6.1.1 规则变更事件接线（AD-55 方案 A）

    /// app 侧库级规则保存收口（EditVaultSheet / IgnoreSettingsView 调用）。
    ///
    /// 顺序硬约束（AD-55 方案 A）：① db 落盘 ② 引擎更新（进程内发射随 setter 自动发生）
    /// ③ 跨进程分布式 post。接收方回读 db 必须见到新值，故 ① 先于 ③。
    /// DEF-113：原 DEF-110 的 do/catch+continue 是 fail-open（db 写失败仍更新引擎+post，
    /// 致 appex 回读 db 旧值覆盖用户编辑，静默丢规则）；现改为 throws 透传——
    /// ① 失败即抛出，②③ 不执行（避免引擎/db 不一致），调用方 catch 后弹 toast 提示用户。
    public func applyLocalRulesEdit(vaultId: String, content: String) throws {
        // ① db 落盘优先（DEF-113：失败即抛出，②③ 不执行）
        let db = VFSDatabase(vaultId: vaultId)
        try db.setIgnoreRules(content)
        // ② 引擎更新（setVaultRules 锁外自动发射进程内事件）
        engine.setVaultRules(vaultId: vaultId, content: content)
        // ③ 跨进程分布式通知（appex 收到后 reloadRulesFromDatabase + notifyIgnoreRulesChanged）
        postDistributedIgnoreRulesChanged(vaultId: vaultId, scope: IgnoreRuleEvent.scopeVault)
    }

    /// app 侧全局规则保存后跨进程发射（IgnoreSettingsView.saveSettings 调用）。
    ///
    /// 调用方已执行 setGlobalPatterns + settings.json 写盘，本方法仅追加分布式 post。
    public func postGlobalRulesChanged() {
        postDistributedIgnoreRulesChanged(vaultId: nil, scope: IgnoreRuleEvent.scopeGlobal)
    }

    /// appex 跨进程回灌（免回声，AD-55 R-4 乒乓断裂点）。
    ///
    /// 从 db 读取规则并用 **非发射变体** 灌入引擎，全程零分布式 post。
    /// 调用方（FileProviderExtension observer）随后显式调 notifyIgnoreRulesChanged。
    public func reloadRulesFromDatabase(vaultId: String) {
        let db = VFSDatabase(vaultId: vaultId)
        do {
            if let cached = try db.getIgnoreRules(), !cached.isEmpty {
                engine.applyVaultRulesNonEmitting(vaultId: vaultId, content: cached)
                Logger.shared.info(.sync, "Vault \(vaultId): Reloaded ignore rules from database (non-emitting, ping-pong break)")
            }
        } catch {
            Logger.shared.warning(.sync, "Vault \(vaultId): Failed to reload ignore rules from database: \(error.localizedDescription)")
        }
    }

    /// 跨进程分布式通知发射（统一经 FileProviderSync 出口广播）。
    private func postDistributedIgnoreRulesChanged(vaultId: String?, scope: String) {
        FileProviderSync.shared.postIgnoreRulesChanged(vaultId: vaultId, scope: scope)
    }

    /// 生成并上传默认的 .clouddriveignore 模板
    public func createDefaultIgnoreFileIfNeeded(vaultId: String, vfs: any VaultIgnoreVFSDelegate) async {
        do {
            try await saveIgnoreRules(vaultId: vaultId, vfs: vfs, content: Self.defaultContent)
            Logger.shared.info(.sync, "Vault \(vaultId): Created default .clouddriveignore")
        } catch {
            Logger.shared.warning(.sync, "Vault \(vaultId): Failed to create default .clouddriveignore: \(error.localizedDescription)")
        }
    }
}
