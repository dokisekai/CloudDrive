//
//  Logger.swift
//  CloudDriveCore
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  统一日志管理器 - 支持多个独立日志文件和系统日志
//

import Foundation
import os.log

/// 日志管理器 - 统一管理所有日志输出
public class Logger {
    public static let shared = Logger()
    
    private let fileManager = FileManager.default
    private let logDirectory: URL
    /// Debug builds retain full diagnostics. Release builds only record
    /// important events; a developer can opt in for a specific process.
    public static let isVerboseEnabled: Bool = {
        #if DEBUG
        return true
        #else
        return ProcessInfo.processInfo.environment["CLOUDDRIVE_VERBOSE_LOGGING"] == "1"
        #endif
    }()
    private let maxLogFileSize: Int64 = (Logger.isVerboseEnabled ? 10 : 2) * 1024 * 1024
    /// 每类别保留的最新日志文件数（B9-F04：原全局 5 < 6 类别致活跃日志被误删 churn；按类别计数杜绝跨类别挤占）
    private let maxLogFilesPerCategory = Logger.isVerboseEnabled ? 5 : 3
    
    private let logQueue = DispatchQueue(label: "com.clouddrive.logger", qos: .utility)
    private let repeatLock = NSLock()
    private struct RepeatEntry {
        var lastWritten: TimeInterval
        var suppressed: Int
    }
    // Only exact repeats are coalesced; distinct errors keep their own entry.
    // Limit the in-memory index even during enormous directory enumerations.
    private struct RepeatKey: Hashable {
        let level: String
        let category: String
        let site: String
        let line: Int
        let message: String
    }
    private var repeats: [RepeatKey: RepeatEntry] = [:]
    private let repeatInterval: TimeInterval = 30
    private let repeatCapacity = 1024
    
    /// 共享 ISO8601 时间戳格式化器（B9-F06）。ISO8601DateFormatter 实例文档声明线程安全，
    /// `static let` 经 dispatch_once 惰性初始化，与 logFiles 的 logQueue 串行化（B9-F05）同属 GCD 模型。
    /// 注：DateFormatter（非 ISO8601）非线程安全，init/rotateLogFile 内 "yyyy-MM-dd" 格式化器仍保持局部创建。
    private static let iso8601Formatter = ISO8601DateFormatter()
    
    // 多个日志文件
    private var logFiles: [String: URL] = [:]
    
    // 系统日志对象 - 用于 Xcode 控制台和 Console.app
    private var osLogs: [String: OSLog] = [:]
    
    // 日志类别
    public enum Category: String, CaseIterable {
        case system = "system"           // 系统日志
        case fileOps = "file-operations" // 文件操作日志
        case webdav = "webdav"          // WebDAV 日志
        case cache = "cache"            // 缓存日志
        case database = "database"      // 数据库日志
        case sync = "sync"              // 同步日志
    }
    
    // 日志级别
    public enum Level: String {
        case debug = "🔍 DEBUG"
        case info = "ℹ️ INFO"
        case warning = "⚠️ WARNING"
        case error = "❌ ERROR"
        case success = "✅ SUCCESS"
        
        var osLogType: OSLogType {
            switch self {
            case .debug: return .debug
            case .info, .success: return .info
            case .warning: return .default
            case .error: return .error
            }
        }
    }
    
    private init() {
        let appDir = CloudDrivePaths.sharedDirectory
        self.logDirectory = appDir.appendingPathComponent("Logs", isDirectory: true)
        
        // 创建日志目录
        try? fileManager.createDirectory(at: logDirectory, withIntermediateDirectories: true, attributes: nil)
        
        // 初始化各类日志文件和系统日志
        let dateFormatter = DateFormatter()
        dateFormatter.dateFormat = "yyyy-MM-dd"
        let dateString = dateFormatter.string(from: Date())
        
        for category in [Category.system, .fileOps, .webdav, .cache, .database, .sync] {
            let logFile = logDirectory.appendingPathComponent("\(category.rawValue)-\(dateString).log")
            logFiles[category.rawValue] = logFile
            
            // 创建对应的系统日志对象
            osLogs[category.rawValue] = OSLog(subsystem: "net.aabg.CloudDrive", category: category.rawValue)
        }
        
        // 清理旧日志
        cleanupOldLogs()
        
        // 写入启动日志
        log(.info, category: .system, "CloudDrive started")
    }
    
    // MARK: - 公共方法
    
    /// Activity/transfer history is separate from this diagnostic channel.
    /// Avoid interpolating, formatting, printing or queuing discarded logs.
    public static func shouldRecord(_ level: Level, category: Category, verbose: Bool) -> Bool {
        if verbose { return true }
        switch level {
        case .warning, .error: return true
        case .success: return category == .system
        case .debug, .info: return false
        }
    }

    private func coalescedMessage(_ message: String, level: Level, category: Category, file: String, line: Int) -> String? {
        guard !Self.isVerboseEnabled, level == .warning || level == .error else { return message }
        // Avoid retaining unbounded payloads, while retaining exact equality.
        guard message.utf8.count <= 4096 else { return message }
        let key = RepeatKey(level: level.rawValue, category: category.rawValue,
                            site: file, line: line, message: message)
        let now = ProcessInfo.processInfo.systemUptime
        repeatLock.lock()
        defer { repeatLock.unlock() }
        if var entry = repeats[key] {
            if now - entry.lastWritten < repeatInterval {
                entry.suppressed += 1
                repeats[key] = entry
                return nil
            }
            repeats[key] = RepeatEntry(lastWritten: now, suppressed: 0)
            return entry.suppressed == 0 ? message : message + " (repeated \(entry.suppressed) times)"
        }
        if repeats.count >= repeatCapacity { repeats.removeAll(keepingCapacity: true) }
        repeats[key] = RepeatEntry(lastWritten: now, suppressed: 0)
        return message
    }

    /// 记录日志
    public func log(_ level: Level, category: Category, _ message: @autoclosure () -> String, file: String = #file, function: String = #function, line: Int = #line) {
        guard Self.shouldRecord(level, category: category, verbose: Self.isVerboseEnabled),
              let message = coalescedMessage(message(), level: level, category: category, file: file, line: line) else { return }
        let timestamp = Self.iso8601Formatter.string(from: Date())
        let fileName = (file as NSString).lastPathComponent
        let logMessage = "[\(timestamp)] [\(level.rawValue)] \(message) (\(fileName):\(line))"
        
        // 1. 输出到标准输出（Xcode 控制台）
        if Self.isVerboseEnabled { print("[\(category.rawValue.uppercased())] \(logMessage)") }
        
        // 2. 输出到系统日志（Console.app 和 log stream）
        if let osLog = osLogs[category.rawValue] {
            // B9-F03 改裁（2026-12-09 AD-176）：%{public} 保留——本通道内容必经 DEF-153 掩码层
            // （CredentialSanitization，如 "dlink":"***" / access_token=***len14），%{public} 可见性
            // 授权基于「内容已掩码」事实；%{private} 化曾致 BaiduPanFailClosedRegression T-8 stdout
            // 掩码断言永假+release 调试可观测性自残，已回退。新增 os_log 输出点红线=必过掩码层。
            os_log("%{public}@", log: osLog, type: level.osLogType, logMessage)
        }
        
        // 3. 异步写入文件
        logQueue.async { [weak self] in
            self?.writeToFile(logMessage, category: category)
        }
    }
    
    /// 便捷方法
    public func debug(_ category: Category, _ message: @autoclosure () -> String, file: String = #file, function: String = #function, line: Int = #line) {
        log(.debug, category: category, message(), file: file, function: function, line: line)
    }
    
    public func info(_ category: Category, _ message: @autoclosure () -> String, file: String = #file, function: String = #function, line: Int = #line) {
        log(.info, category: category, message(), file: file, function: function, line: line)
    }
    
    public func warning(_ category: Category, _ message: @autoclosure () -> String, file: String = #file, function: String = #function, line: Int = #line) {
        log(.warning, category: category, message(), file: file, function: function, line: line)
    }
    
    public func error(_ category: Category, _ message: @autoclosure () -> String, file: String = #file, function: String = #function, line: Int = #line) {
        log(.error, category: category, message(), file: file, function: function, line: line)
    }
    
    public func success(_ category: Category, _ message: @autoclosure () -> String, file: String = #file, function: String = #function, line: Int = #line) {
        log(.success, category: category, message(), file: file, function: function, line: line)
    }
    
    /// 获取指定类别的日志文件路径
    public func getLogFilePath(for category: Category) -> String? {
        // B9-F05：logFiles 字典跨线程读写竞争——读路径经 logQueue.sync 串行化，
        // 与 writeToFile/rotateLogFile（已在 logQueue 上）的写访问互斥。
        // 无内部调用方处于 logQueue（三者均不回调本方法），sync 无死锁风险。
        return logQueue.sync { logFiles[category.rawValue]?.path }
    }
    
    /// 获取所有日志文件
    public func getAllLogFiles() -> [URL] {
        guard let files = try? fileManager.contentsOfDirectory(
            at: logDirectory,
            includingPropertiesForKeys: [.creationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        
        return files.filter { $0.pathExtension == "log" }
            .sorted { url1, url2 in
                let date1 = (try? url1.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? Date.distantPast
                let date2 = (try? url2.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? Date.distantPast
                return date1 > date2
            }
    }
    
    // MARK: - 私有方法
    
    private func writeToFile(_ message: String, category: Category) {
        guard let logFile = logFiles[category.rawValue] else { return }
        
        let data = (message + "\n").data(using: .utf8) ?? Data()
        
        if fileManager.fileExists(atPath: logFile.path) {
            // 追加到现有文件
            if let fileHandle = try? FileHandle(forWritingTo: logFile) {
                fileHandle.seekToEndOfFile()
                fileHandle.write(data)
                fileHandle.closeFile()
            }
        } else {
            // 创建新文件
            try? data.write(to: logFile, options: [.atomic])
            // DEF-157：显式收紧新建日志文件权限位为 0600（owner rw only）。
            // 纵深防御——此前仅靠日志目录 0700 + 进程 umask 兜底，umask 可被宿主环境放宽，
            // 致落盘文件继承 0644 等宽松位（DEF-153 已对日志内容源头脱敏，本处为通道级加固）。
            // 与 VFSEncryption / 已撤销的恢复备份存储（AD-89 R-b）的 0600 范式对齐。
            try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: logFile.path)
        }
        
        // 检查文件大小
        if let attributes = try? fileManager.attributesOfItem(atPath: logFile.path),
           let fileSize = attributes[.size] as? Int64,
           fileSize > maxLogFileSize {
            rotateLogFile(category: category)
        }
    }
    
    private func rotateLogFile(category: Category) {
        guard let logFile = logFiles[category.rawValue] else { return }
        
        // 重命名当前日志文件
        let timestamp = Int(Date().timeIntervalSince1970)
        let rotatedFile = logDirectory.appendingPathComponent("\(category.rawValue)-\(timestamp).log")
        try? fileManager.moveItem(at: logFile, to: rotatedFile)
        
        // 创建新的日志文件
        let dateFormatter = DateFormatter()
        dateFormatter.dateFormat = "yyyy-MM-dd"
        let dateString = dateFormatter.string(from: Date())
        let newLogFile = logDirectory.appendingPathComponent("\(category.rawValue)-\(dateString).log")
        logFiles[category.rawValue] = newLogFile
        
        // 清理旧日志
        cleanupOldLogs()
    }
    
    private func cleanupOldLogs() {
        // B9-F04：原全局保留 5 个 < 6 类别，活跃日志被误删后重建致 churn。
        // 改按类别分组，每类别独立保留最新 N 个（含轮转产生的带时间戳文件）。
        let allFiles = getAllLogFiles() // 已按 creationDate 倒序（最新在前）
        var byCategory: [String: [URL]] = [:]
        for file in allFiles {
            let name = file.lastPathComponent
            for category in Category.allCases {
                if name.hasPrefix(category.rawValue + "-") {
                    byCategory[category.rawValue, default: []].append(file)
                    break
                }
            }
        }
        for (_, files) in byCategory {
            for file in files.dropFirst(maxLogFilesPerCategory) {
                try? fileManager.removeItem(at: file)
            }
        }
    }
}

// MARK: - 便捷全局函数

public func logDebug(_ category: Logger.Category, _ message: @autoclosure () -> String, file: String = #file, function: String = #function, line: Int = #line) {
    Logger.shared.debug(category, message(), file: file, function: function, line: line)
}

public func logInfo(_ category: Logger.Category, _ message: @autoclosure () -> String, file: String = #file, function: String = #function, line: Int = #line) {
    Logger.shared.info(category, message(), file: file, function: function, line: line)
}

public func logWarning(_ category: Logger.Category, _ message: @autoclosure () -> String, file: String = #file, function: String = #function, line: Int = #line) {
    Logger.shared.warning(category, message(), file: file, function: function, line: line)
}

public func logError(_ category: Logger.Category, _ message: @autoclosure () -> String, file: String = #file, function: String = #function, line: Int = #line) {
    Logger.shared.error(category, message(), file: file, function: function, line: line)
}

public func logSuccess(_ category: Logger.Category, _ message: @autoclosure () -> String, file: String = #file, function: String = #function, line: Int = #line) {
    Logger.shared.success(category, message(), file: file, function: function, line: line)
}