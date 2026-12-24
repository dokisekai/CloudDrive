//
//  IgnoreRuleEngine.swift
//  CloudDriveCore
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  三层协同忽略规则引擎（内置规则 + 软件全局规则 + 加密库级规则 + 访达排除）
//

import Foundation
import CloudDriveContracts
import CloudDrivePersistence
import CloudDriveSupport

public enum IgnoreRuleSource: String, Codable, Comparable, Sendable {
    case builtin   = "builtin"    // 内置系统元数据规则
    case global    = "global"     // 软件级全局规则（对所有加密库生效）
    case vault     = "vault"      // 加密库规则（来自 .clouddriveignore）
    case user      = "user"       // 访达用户右键手动排除（最高优先级）
    
    public static func < (lhs: Self, rhs: Self) -> Bool {
        let order: [Self] = [.builtin, .global, .vault, .user]
        let leftIdx = order.firstIndex(of: lhs) ?? 0
        let rightIdx = order.firstIndex(of: rhs) ?? 0
        return leftIdx < rightIdx
    }
}

public struct IgnoreRule: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let pattern: String        // 规则原模式，如 "target/", "*.pyc", "!important.log"
    public let cleanPattern: String   // 去除前导 ! 的纯模式
    public let source: IgnoreRuleSource
    public let isNegation: Bool       // 是否为 ! 开头的反向放行规则
    public let comment: String?
    
    public init(pattern: String, source: IgnoreRuleSource, comment: String? = nil) {
        let trimmed = pattern.trimmingCharacters(in: .whitespaces)
        self.id = UUID().uuidString
        self.isNegation = trimmed.hasPrefix("!")
        self.pattern = trimmed
        self.cleanPattern = isNegation ? String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces) : trimmed
        self.source = source
        self.comment = comment
    }
}

public final class IgnoreRuleEngine {
    public static let shared = IgnoreRuleEngine()
    
    private let lock = NSLock()

    // Finder may evaluate the same patterns thousands of times per enumeration.
    // Cache immutable compiled expressions, not decisions: edits take effect
    // immediately and memory stays bounded across vaults.
    private let compiledPatterns: NSCache<NSString, NSRegularExpression> = {
        let cache = NSCache<NSString, NSRegularExpression>()
        cache.countLimit = 512
        return cache
    }()
    
    // MARK: - 0. 内置硬编码系统规则 (Builtin)
    
    public static let builtinRules: [IgnoreRule] = [
        // macOS 系统文件
        IgnoreRule(pattern: ".DS_Store", source: .builtin, comment: "macOS 文件夹元数据"),
        IgnoreRule(pattern: "._*", source: .builtin, comment: "macOS 资源 Fork 文件"),
        IgnoreRule(pattern: ".AppleDouble", source: .builtin, comment: "AppleDouble 目录"),
        IgnoreRule(pattern: ".Trashes", source: .builtin, comment: "macOS 废纸篓"),
        IgnoreRule(pattern: ".Spotlight-V100", source: .builtin, comment: "Spotlight 索引"),
        IgnoreRule(pattern: ".fseventsd", source: .builtin, comment: "FSEvents 事件流"),
        
        // Windows 系统文件
        IgnoreRule(pattern: "Thumbs.db", source: .builtin, comment: "Windows 缩略图数据库"),
        IgnoreRule(pattern: "desktop.ini", source: .builtin, comment: "Windows 文件夹配置"),
        IgnoreRule(pattern: "ehthumbs.db", source: .builtin, comment: "Windows 媒体缩略图"),
        IgnoreRule(pattern: "$RECYCLE.BIN/", source: .builtin, comment: "Windows 回收站"),
        
        // Office temporary lock files
        IgnoreRule(pattern: "~$*", source: .builtin, comment: "Microsoft Office temporary lock file"),
        
        // 同步排除规则 (iCloud 规范)
        IgnoreRule(pattern: "*.nosync", source: .builtin, comment: "排除同步的文件 (iCloud 规范)"),
        IgnoreRule(pattern: "*.nosync/", source: .builtin, comment: "排除同步的目录 (iCloud 规范)"),
        IgnoreRule(pattern: ".nosync", source: .builtin, comment: "排除同步标记文件"),
    ]
    
    // MARK: - 开发者常用预设模板
    
    public static let developerPresets: [String: [String]] = [
        "Node.js": [
            "node_modules/",
            ".npm/",
            ".yarn/",
            ".pnpm-store/",
            "bower_components/"
        ],
        "Rust": [
            "target/",
            "**/*.rs.bk"
        ],
        "Java / Kotlin / Gradle": [
            "target/",
            "build/",
            ".gradle/",
            "out/",
            "*.class"
        ],
        "Python": [
            "__pycache__/",
            "*.py[cod]",
            "*$py.class",
            ".venv/",
            "venv/",
            "env/",
            ".tox/",
            "*.egg-info/",
            ".pytest_cache/"
        ],
        "Swift / Xcode": [
            "DerivedData/",
            "*.xcworkspace/xcuserdata/",
            "*.xcuserdatad/",
            ".build/"
        ],
        "IDE 配置": [
            ".idea/",
            ".vscode/",
            "*.iml",
            "*.swp",
            "*.swo",
            "*~"
        ],
        "版本控制 (VCS)": [
            ".git/",
            ".svn/",
            ".hg/"
        ],
        "通用缓存与日志": [
            ".cache/",
            "tmp/",
            "temp/",
            "*.tmp",
            "*.log",
            "*.bak"
        ]
    ]
    
    // MARK: - 内部规则存储
    
    /// 全局规则列表
    private var globalRules: [IgnoreRule] = []
    
    /// 库级规则映射表 (vaultId -> [IgnoreRule])
    private var vaultRules: [String: [IgnoreRule]] = [:]
    
    /// 用户在访达右键手动排除的文件/目录列表 (vaultId -> Set<relativePath>)
    private var userExclusions: [String: Set<String>] = [:]
    
    /// 是否启用内置规则
    public var enableBuiltinRules: Bool = true
    
    private init() {
        loadGlobalRulesFromSettings()
    }
    
    // MARK: - 全局规则管理 (软件级别)
    
    public func setGlobalPatterns(_ patterns: [String]) {
        assignGlobalRules(patterns)

        // REQ001-D.6.1.1（AD-55 方案 A 进程内层）：锁释放后发射进程内事件。
        // 载荷最小化（R-1①）：vaultId=nil（global scope）+ revision 时间戳。
        postIgnoreRulesDidChange(vaultId: nil, scope: IgnoreRuleEvent.scopeGlobal)
    }

    /// REQ001-D.6.1.2（DEF-161 方案 B）：setGlobalPatterns 的锁段原样抽取——锁内 compactMap
    /// 赋值 globalRules，不 post。供发射变体（setGlobalPatterns）与非发射变体
    /// （applyGlobalRulesNonEmitting）共用，杜绝两份锁段漂移。
    private func assignGlobalRules(_ patterns: [String]) {
        lock.lock()
        self.globalRules = patterns.compactMap { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { return nil }
            return IgnoreRule(pattern: trimmed, source: .global)
        }
        lock.unlock()
    }

    /// REQ001-D.6.1.2（DEF-161 方案 B）：全局规则非发射变体——仅更新内存规则，不 post 通知。
    ///
    /// 对称 applyVaultRulesNonEmitting（:209-215）范式。专供 appex 跨进程回灌路径
    /// （FileProviderExtension observer L285）使用：回灌若调发射变体 → 进程内事件再触发 →
    /// 与显式 notifyIgnoreRulesChanged 双调用（T-12 计数==2 双触发）。本方法=断裂点。
    public func applyGlobalRulesNonEmitting(_ patterns: [String]) {
        assignGlobalRules(patterns)
        // 故意不 post：回灌路径的 notify 由调用方显式发起（FPExt L286 唯一触发点，T-12 计数==1）
    }
    
    public func getGlobalPatterns() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return globalRules.map { $0.pattern }
    }
    
    /// REQ001-D.6.1.2（DEF-161 方案 B）：emitting 参数分流——true（默认）=发射变体
    /// （private init() 走默认 true 零行为变更）；false=非发射变体（appex 回灌路径显式 notify 唯一触发点）。
    public func loadGlobalRulesFromSettings(emitting: Bool = true) {
        let settingsFile = CloudDrivePaths.sharedDirectory.appendingPathComponent("settings.json")
        guard let data = try? Data(contentsOf: settingsFile),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let patterns = json["globalIgnorePatterns"] as? [String] else {
            // 若没有设置，默认注入基础开发者预设（如 node_modules/, target/, .git/ 等）
            let defaults = ["node_modules/", "target/", ".git/", ".idea/", ".vscode/", ".cache/", "*.log"]
            if emitting { setGlobalPatterns(defaults) } else { applyGlobalRulesNonEmitting(defaults) }
            return
        }
        if emitting { setGlobalPatterns(patterns) } else { applyGlobalRulesNonEmitting(patterns) }
    }
    
    // MARK: - 加密库规则管理 (库级别，来自 .clouddriveignore)
    
    public func setVaultRules(vaultId: String, content: String) {
        lock.lock()
        let rules = parseIgnoreContent(content, source: .vault)
        self.vaultRules[vaultId] = rules
        lock.unlock()

        // REQ001-D.6.1.1（AD-55 方案 A 进程内层）：锁释放后发射进程内事件。
        postIgnoreRulesDidChange(vaultId: vaultId, scope: IgnoreRuleEvent.scopeVault)
    }

    /// REQ001-D.6.1.1（AD-55 R-4 免回声）：非发射变体——仅更新内存规则，不 post 通知。
    ///
    /// 专供 appex 跨进程回灌路径（`VaultIgnoreManager.reloadRulesFromDatabase`）使用。
    /// 回灌若调发射变体 → 进程内事件再触发 → 与显式 notifyIgnoreRulesChanged 双调用；
    /// 且若 setter 直发跨进程通知则双进程无限乒乓（§3 缺口 4）。本方法=乒乓断裂点。
    public func applyVaultRulesNonEmitting(vaultId: String, content: String) {
        lock.lock()
        let rules = parseIgnoreContent(content, source: .vault)
        self.vaultRules[vaultId] = rules
        lock.unlock()
        // 故意不 post：回灌路径的 notifyIgnoreRulesChanged 由调用方显式发起
    }

    /// REQ001-D.6.1.1：进程内事件发射辅助（锁外调用，AD-55 R-1① 最小载荷）。
    private func postIgnoreRulesDidChange(vaultId: String?, scope: String) {
        var userInfo: [String: Any] = [
            IgnoreRuleEvent.scopeKey: scope,
            IgnoreRuleEvent.revisionKey: Date().timeIntervalSince1970
        ]
        if let vaultId {
            userInfo[IgnoreRuleEvent.vaultIdKey] = vaultId
        }
        NotificationCenter.default.post(
            name: .ignoreRulesDidChange,
            object: nil,
            userInfo: userInfo
        )
    }
    
    public func getVaultRules(vaultId: String) -> [IgnoreRule] {
        lock.lock()
        defer { lock.unlock() }
        return vaultRules[vaultId] ?? []
    }
    
    public func parseIgnoreContent(_ content: String, source: IgnoreRuleSource) -> [IgnoreRule] {
        return content.components(separatedBy: .newlines).compactMap { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { return nil }
            return IgnoreRule(pattern: trimmed, source: source)
        }
    }
    
    /// Root-anchored literal rules are precise (not name-wide) and are stored
    /// in the existing per-vault ignore document. Refuse ambiguous glob names
    /// rather than excluding a different file or sibling.
    public static func exactFileRule(path: String) -> String? {
        guard !path.isEmpty, path == path.trimmingCharacters(in: .whitespacesAndNewlines),
              !path.hasPrefix("/"), !path.hasSuffix("/"),
              !path.contains(where: { $0.isNewline || "*?[]\\{}".contains($0) }),
              path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy({
                  !$0.isEmpty && $0 != "." && $0 != ".."
              }) else { return nil }
        return "/" + path
    }

    public func hasExactFileExclusion(vaultId: String, path: String) -> Bool {
        guard let rule = Self.exactFileRule(path: path) else { return false }
        lock.lock()
        defer { lock.unlock() }
        return vaultRules[vaultId]?.last(where: { $0.cleanPattern == rule })?.isNegation == false
    }

    // MARK: - 访达用户排除管理 (Level 3)
    
    public func setUserExcluded(vaultId: String, path: String, isExcluded: Bool) {
        lock.lock()
        defer { lock.unlock() }
        
        let normPath = normalizePath(path)
        var set = userExclusions[vaultId] ?? Set<String>()
        if isExcluded {
            set.insert(normPath)
        } else {
            set.remove(normPath)
        }
        userExclusions[vaultId] = set
        saveUserExclusions(vaultId: vaultId)
    }
    
    public func isUserExcluded(vaultId: String, path: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        
        let normPath = normalizePath(path)
        guard let set = userExclusions[vaultId] else { return false }
        
        // 检查自身或任意父级目录是否在排除名单中
        if set.contains(normPath) { return true }
        var current = normPath
        while current.contains("/") {
            current = (current as NSString).deletingLastPathComponent
            if set.contains(current) { return true }
        }
        return false
    }
    
    private lazy var exclusionsDB: SQLiteConnection? = {
        let dbURL = CloudDrivePaths.sharedDirectory.appendingPathComponent("ignore_exclusions.db")
        let conn = SQLiteConnection(dbPath: dbURL)
        do {
            try conn.execute(sql: """
                CREATE TABLE IF NOT EXISTS user_exclusions (
                    vault_id TEXT NOT NULL,
                    path     TEXT NOT NULL,
                    PRIMARY KEY (vault_id, path)
                );
                """)
            return conn
        } catch {
            NSLog("⚠️ [IgnoreRuleEngine] Failed to initialize ignore_exclusions.db: %@", error.localizedDescription)
            return nil
        }
    }()

    public func loadUserExclusions(vaultId: String) {
        var loaded: Set<String> = []
        if let conn = exclusionsDB, let handle = try? conn.getHandle() {
            if let stmt = try? SQLiteStatement(db: handle, sql: "SELECT path FROM user_exclusions WHERE vault_id = ?;") {
                stmt.bindText(vaultId, at: 1)
                while stmt.step() == SQLiteStatement.rowCode {
                    loaded.insert(normalizePath(stmt.columnText(at: 0)))
                }
            }
        }

        // 兼容迁移旧版 ignore_exclusions_<vaultId>.json -> SQLite
        let legacyFile = CloudDrivePaths.sharedDirectory.appendingPathComponent("ignore_exclusions_\(vaultId).json")
        if loaded.isEmpty,
           let data = try? Data(contentsOf: legacyFile),
           let list = try? JSONDecoder().decode([String].self, from: data) {
            let migrated = Set(list.map { normalizePath($0) })
            loaded = migrated
            persistExclusionsToSQLite(vaultId: vaultId, paths: migrated)
            let backup = legacyFile.appendingPathExtension("bak.\(Int(Date().timeIntervalSince1970))")
            try? FileManager.default.moveItem(at: legacyFile, to: backup)
        }

        guard !loaded.isEmpty else { return }
        lock.lock()
        userExclusions[vaultId] = loaded
        lock.unlock()
    }
    
    private func saveUserExclusions(vaultId: String) {
        let set = userExclusions[vaultId] ?? []
        persistExclusionsToSQLite(vaultId: vaultId, paths: set)
    }

    private func persistExclusionsToSQLite(vaultId: String, paths: Set<String>) {
        guard let conn = exclusionsDB else { return }
        do {
            try conn.withTransaction {
                let handle = try conn.getHandle()
                let del = try SQLiteStatement(db: handle, sql: "DELETE FROM user_exclusions WHERE vault_id = ?;")
                del.bindText(vaultId, at: 1)
                _ = del.step()
                for path in paths {
                    let ins = try SQLiteStatement(db: handle, sql: "INSERT OR IGNORE INTO user_exclusions (vault_id, path) VALUES (?, ?);")
                    ins.bindText(vaultId, at: 1)
                    ins.bindText(normalizePath(path), at: 2)
                    _ = ins.step()
                }
            }
        } catch {
            NSLog("⚠️ [IgnoreRuleEngine] Failed to persist user exclusions to SQLite: %@", error.localizedDescription)
        }
    }
    
    // MARK: - 核心判定逻辑 (Core Matching)
    
    /// 判定指定路径是否应该被忽略
    /// - Parameters:
    ///   - path: 文件或目录的完整相对路径（如 "my-project/node_modules/lodash/index.js"）
    ///   - name: 文件或目录名（如 "node_modules"）
    ///   - isDirectory: 是否为文件夹
    ///   - vaultId: 所属 Vault ID
    public func shouldIgnore(path: String, name: String, isDirectory: Bool, vaultId: String) -> Bool {
        evaluateIgnore(path: path, name: name, isDirectory: isDirectory, vaultId: vaultId)
    }

    /// Preview removing an exact positive file rule without changing the engine
    /// or cloud document. Other ignore sources remain authoritative.
    public func wouldIgnoreAfterRemovingExactFileRule(path: String, name: String, vaultId: String,
                                                        vaultRuleContent: String? = nil) -> Bool {
        guard let exact = Self.exactFileRule(path: path) else { return true }
        return evaluateIgnore(path: path, name: name, isDirectory: false, vaultId: vaultId,
                              vaultOverride: vaultRuleContent.map { parseIgnoreContent($0, source: .vault) },
                              removingExactRule: exact)
    }

    private func evaluateIgnore(path: String, name: String, isDirectory: Bool, vaultId: String,
                                vaultOverride: [IgnoreRule]? = nil, removingExactRule: String? = nil) -> Bool {
        // 规则文件自身从不被忽略（保证可读取和更新）
        if name == ".clouddriveignore" {
            return false
        }
        
        // System-generated metadata and the retired CloudDrive thumbnail
        // catalog stay local regardless of optional user ignore rules.
        // Historical remote files are never removed automatically by this check.
        let normPath = normalizePath(path)
        let components = normPath.split(separator: "/").map(String.init) + [name]
        let systemNames: Set<String> = [
            ".ds_store", ".appledouble", ".trashes", ".spotlight-v100", ".fseventsd",
            "thumbs.db", "desktop.ini", "ehthumbs.db", "$recycle.bin", ".thumbnails.catalog"
        ]
        if components.contains(where: { value in
            let folded = value.lowercased()
            return systemNames.contains(folded) || folded.hasPrefix("._")
        }) { return true }

        // 1. 用户手动排除（最高优先级，直接忽略）
        if isUserExcluded(vaultId: vaultId, path: normPath) {
            return true
        }
        
        lock.lock()
        var rulesToEvaluate: [IgnoreRule] = []
        if enableBuiltinRules {
            rulesToEvaluate.append(contentsOf: Self.builtinRules)
        }
        rulesToEvaluate.append(contentsOf: globalRules)
        if let vRules = vaultOverride ?? vaultRules[vaultId] {
            if let removingExactRule {
                rulesToEvaluate.append(contentsOf: vRules.filter { $0.isNegation || $0.cleanPattern != removingExactRule })
            } else {
                rulesToEvaluate.append(contentsOf: vRules)
            }
        }
        lock.unlock()
        
        var isIgnored = false
        
        // 按顺序评估规则，后出现的规则（包括 ! 取反规则）覆盖前出现的规则
        for rule in rulesToEvaluate {
            if matches(rule: rule, path: normPath, name: name, isDirectory: isDirectory) {
                isIgnored = !rule.isNegation
            }
        }
        
        return isIgnored
    }
    
    // MARK: - 单条规则匹配算法
    
    private func matches(rule: IgnoreRule, path: String, name: String, isDirectory: Bool) -> Bool {
        var pattern = rule.cleanPattern
        
        // 1. 如果 pattern 以 / 结尾，则此规则仅对目录生效
        if pattern.hasSuffix("/") {
            if !isDirectory && !path.hasSuffix("/") {
                // 如果当前项不是目录，但上层路径中包含该目录模式，依然匹配
                let dirPattern = String(pattern.dropLast())
                if matchesPathComponent(pattern: dirPattern, path: path) {
                    return true
                }
                return false
            }
            pattern = String(pattern.dropLast())
        }
        
        // 2. 如果 pattern 不包含 /，则匹配任意层级的同名文件/目录
        if !pattern.contains("/") {
            // 对当前名称匹配
            if fnmatch(pattern: pattern, text: name) {
                return true
            }
            // 对路径中的任何一级组件匹配（例如 node_modules/ 下的子文件）
            let components = path.components(separatedBy: "/")
            for comp in components where !comp.isEmpty {
                if fnmatch(pattern: pattern, text: comp) {
                    return true
                }
            }
            return false
        }
        
        // 3. 如果 pattern 以 / 开头，表示从根路径起匹配
        if pattern.hasPrefix("/") {
            let rootPattern = String(pattern.dropFirst())
            if Self.exactFileRule(path: rootPattern) == pattern {
                return rootPattern == path
            }
            return fnmatch(pattern: rootPattern, text: path)
        }
        
        // 4. 包含 / 但不以 / 开头的路径，支持跨层级匹配
        if fnmatch(pattern: pattern, text: path) {
            return true
        }
        
        // 允许通配子路径匹配 (例如 "target/debug" 匹配 "app/target/debug/app.o")
        return path.contains(pattern)
    }
    
    private func matchesPathComponent(pattern: String, path: String) -> Bool {
        let comps = path.components(separatedBy: "/")
        for comp in comps where !comp.isEmpty {
            if fnmatch(pattern: pattern, text: comp) {
                return true
            }
        }
        return false
    }
    
    /// 标准 Glob 单层/跨层通配符匹配算法
    private func fnmatch(pattern: String, text: String) -> Bool {
        if pattern == text { return true }
        if pattern == "*" && !text.isEmpty { return true }
        
        let key = pattern as NSString
        let regex: NSRegularExpression
        if let cached = compiledPatterns.object(forKey: key) {
            regex = cached
        } else {
            guard let compiled = compileGlob(pattern) else {
                return pattern.lowercased() == text.lowercased()
            }
            compiledPatterns.setObject(compiled, forKey: key)
            regex = compiled
        }
        let range = NSRange(location: 0, length: (text as NSString).length)
        return regex.firstMatch(in: text, options: [], range: range) != nil
    }

    private func compileGlob(_ pattern: String) -> NSRegularExpression? {
        // 转义正则表达式特殊字符，保留 * 与 ?
        var regexStr = "^"
        var i = pattern.startIndex
        while i < pattern.endIndex {
            let c = pattern[i]
            switch c {
            case "*":
                let next = pattern.index(after: i)
                if next < pattern.endIndex && pattern[next] == "*" {
                    // ** 匹配任意字符（包括 /）
                    regexStr += ".*"
                    i = pattern.index(after: next)
                    continue
                } else {
                    // * 匹配除了 / 以外的字符
                    regexStr += "[^/]*"
                }
            case "?":
                regexStr += "[^/]"
            case ".", "(", ")", "+", "|", "^", "$", "@", "%":
                regexStr += "\\\(c)"
            case "[", "]":
                regexStr += String(c)
            default:
                regexStr += String(c)
            }
            i = pattern.index(after: i)
        }
        regexStr += "$"
        
        return try? NSRegularExpression(pattern: regexStr, options: [.caseInsensitive])
    }

    private func normalizePath(_ path: String) -> String {
        var p = path.trimmingCharacters(in: .whitespacesAndNewlines)
        while p.hasPrefix("/") { p = String(p.dropFirst()) }
        while p.hasSuffix("/") { p = String(p.dropLast()) }
        return p
    }
}
