//
//  FolderProgressAggregator.swift
//  CloudDriveSystem
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  macOS Finder 原生文件夹级联进度聚合器 (iCloud Drive 级全属性聚合与平滑防抖)
//

import Foundation
import CloudDriveContracts
import CloudDriveSupport

/// 文件夹层级进度聚合器
/// 负责追踪所有活跃文件传输，并向祖先文件夹级联发布 NSProgress，
/// 使 macOS Finder 在文件夹图标上显示同步圆环进度 (iCloud 体验)。
public final class FolderProgressAggregator: @unchecked Sendable {
    public static let shared = FolderProgressAggregator()
    
    public static let folderProgressDidUpdateNotification = Notification.Name("com.clouddrive.folderProgress.didUpdate")
    public static let folderProgressDidCompleteNotification = Notification.Name("com.clouddrive.folderProgress.didComplete")
    
    private struct ActiveItem {
        var completedBytes: Int64
        let totalBytes: Int64
        var speedBytesPerSec: Int64
    }
    
    private struct FolderState {
        let folderURL: URL
        let progress: Progress
        var activeItems: [String: ActiveItem] // [fileId: ActiveItem]
        var historicalCompletedBytes: Int64
        var historicalCompletedFiles: Int = 0
        var hadFailure: Bool = false
        var pendingFinishWorkItem: DispatchWorkItem?
        var finishToken: UUID? = nil
        var lastNotifiedTime: Date
    }
    
    private struct FolderKey: Hashable {
        let path: String
        let downloading: Bool
    }
    // A download and an upload in the same directory are different operations.
    private var folderStates: [FolderKey: FolderState] = [:]
    private var fileToAncestorPaths: [String: [FolderKey]] = [:]
    private let lock = NSLock()
    
    private init() {}
    
    /// 当子文件开始传输时调用，向所有祖先目录注册并发布/更新进度
    public func fileDidStart(
        fileId: String,
        fileURL: URL,
        mountRootURL: URL,
        totalBytes: Int64,
        kind: Progress.FileOperationKind
    ) {
        lock.lock()
        defer { lock.unlock() }
        
        // 幂等防护：如果该 fileId 先前已处于活动状态（例如网络重试），先清理历史映射（非完成模式）
        if fileToAncestorPaths[fileId] != nil {
            internalFinishFile(fileId: fileId, isSuccess: false, markFailure: false)
        }
        
        let ancestorURLs = resolveAncestorDirectoryURLs(fileURL: fileURL, mountRootURL: mountRootURL)
        guard !ancestorURLs.isEmpty else { return }
        
        let ancestorPaths = ancestorURLs.map { FolderKey(path: canonicalPath(for: $0), downloading: kind == .downloading) }
        fileToAncestorPaths[fileId] = ancestorPaths
        
        let now = Date()
        for folderURL in ancestorURLs {
            let path = FolderKey(path: canonicalPath(for: folderURL), downloading: kind == .downloading)
            var state: FolderState
            if let existing = folderStates[path] {
                state = existing
                // 如果存在待注销的延时任务，取消它（防频闪）
                state.pendingFinishWorkItem?.cancel()
                state.pendingFinishWorkItem = nil
                state.finishToken = nil
            } else {
                let unitCount = totalBytes > 0 ? totalBytes : 100
                let progress = Progress(totalUnitCount: unitCount)
                progress.kind = .file
                progress.fileOperationKind = kind
                progress.fileURL = folderURL
                progress.isPausable = false
                progress.isCancellable = false
                
                // 注入 Apple 官方 UserInfo 元数据 (Finder 状态栏标准支持)
                progress.setUserInfoObject(kind, forKey: .fileOperationKindKey)
                progress.setUserInfoObject(folderURL, forKey: .fileURLKey)
                progress.publish()
                
                state = FolderState(
                    folderURL: folderURL,
                    progress: progress,
                    activeItems: [:],
                    historicalCompletedBytes: 0,
                    pendingFinishWorkItem: nil,
                    lastNotifiedTime: now
                )
            }
            
            state.activeItems[fileId] = ActiveItem(completedBytes: 0, totalBytes: totalBytes, speedBytesPerSec: 0)
            updateAggregatedUnits(for: &state)
            folderStates[path] = state
        }
    }
    
    /// 当子文件传输进度更新时调用，向上递归刷新各祖先目录的完成字节数及速率
    public func fileDidUpdate(fileId: String, completedBytes: Int64, speedBytesPerSec: Int64 = 0) {
        lock.lock()
        defer { lock.unlock() }
        
        guard let ancestorPaths = fileToAncestorPaths[fileId] else { return }
        let now = Date()
        
        for path in ancestorPaths {
            guard var state = folderStates[path] else { continue }
            if var item = state.activeItems[fileId] {
                item.completedBytes = completedBytes
                item.speedBytesPerSec = speedBytesPerSec
                state.activeItems[fileId] = item
                state.lastNotifiedTime = now
                updateAggregatedUnits(for: &state)
                folderStates[path] = state
            }
        }
    }
    
    /// 当子文件传输完成或取消时调用
    public func fileDidFinish(fileId: String, succeeded: Bool = true) {
        lock.lock()
        defer { lock.unlock() }
        internalFinishFile(fileId: fileId, isSuccess: succeeded, markFailure: !succeeded)
    }
    
    /// 强制清理指定挂载点下或全量活跃文件夹进度 (用于保险库锁定 / 卸载生命周期)
    public func unpublishAll(under mountRootURL: URL? = nil) {
        lock.lock()
        defer { lock.unlock() }
        
        if let mountRoot = mountRootURL {
            let rootPrefix = canonicalPath(for: mountRoot)
            // 退化守卫（T-9）：mountRoot 为文件系统根 "/" 非 CloudDrive 真实场景（CloudStorage 子目录级）；
            // rootPrefix == "/" 时 rootPrefix + "/" = "//" 会使所有真实路径失配（matchingKeys 为空=静默不清理），
            // 此时走全清分支兜底（语义等价 under: nil），避免退化根下清理失效。
            if rootPrefix == "/" {
                for (_, state) in folderStates {
                    state.pendingFinishWorkItem?.cancel()
                    state.progress.unpublish()
                }
                folderStates.removeAll()
                fileToAncestorPaths.removeAll()
                return
            }
            // 严格后代判定：带 "/" 边界防兄弟前缀路径误命中（DEF-057）。
            // folderStates 键均为后代路径（mount 根自身不入 folderStates，见 fileDidStart L99 排除 mountRoot），
            // 故 hasPrefix(rootPrefix + "/") 不漏本域条目，且严格排除兄弟挂载根（如 /m/CD-Vault vs /m/CD-VaultB）。
            let matchingKeys = folderStates.keys.filter {
                $0.path.hasPrefix(rootPrefix + "/")
            }
            for key in matchingKeys {
                if let state = folderStates.removeValue(forKey: key) {
                    state.pendingFinishWorkItem?.cancel()
                    state.progress.unpublish()
                }
            }
            fileToAncestorPaths = fileToAncestorPaths.compactMapValues { paths in
                let filtered = paths.filter { !$0.path.hasPrefix(rootPrefix + "/") }
                return filtered.isEmpty ? nil : filtered
            }
        } else {
            for (_, state) in folderStates {
                state.pendingFinishWorkItem?.cancel()
                state.progress.unpublish()
            }
            folderStates.removeAll()
            fileToAncestorPaths.removeAll()
        }
    }
    
    /// 重置所有文件夹进度（注销并清空）
    public func reset() {
        unpublishAll(under: nil)
    }
    
    /// 获取当前正在广播进度的活跃文件夹路径列表 (供测试及监控)
    public func getActiveFolderPaths() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return Array(Set(folderStates.keys.map(\.path)))
    }
    
    /// 获取指定文件夹的聚合进度 (completedBytes, totalBytes)
    public func getFolderProgress(for path: String, kind: Progress.FileOperationKind? = nil) -> (completedBytes: Int64, totalBytes: Int64)? {
        lock.lock()
        defer { lock.unlock() }
        let key = path.precomposedStringWithCanonicalMapping
        let states = folderStates.filter { folderKey, _ in
            folderKey.path == key && (kind == nil || folderKey.downloading == (kind == .downloading))
        }.values
        guard !states.isEmpty else { return nil }
        return (states.reduce(0) { $0 + $1.progress.completedUnitCount },
                states.reduce(0) { $0 + $1.progress.totalUnitCount })
    }
    
    // MARK: - Private Helpers
    
    private func internalFinishFile(fileId: String, isSuccess: Bool = true, markFailure: Bool = false) {
        guard let ancestorPaths = fileToAncestorPaths.removeValue(forKey: fileId) else { return }
        
        for path in ancestorPaths {
            guard var state = folderStates[path] else { continue }
            if markFailure { state.hadFailure = true }
            if let item = state.activeItems.removeValue(forKey: fileId) {
                if isSuccess {
                    // 将已完成的字节累计入历史，保证进度单调递增不回退
                    let done = max(1, item.totalBytes)
                    state.historicalCompletedBytes += done
                    state.historicalCompletedFiles += 1
                }
            }
            
            if state.activeItems.isEmpty {
                guard isSuccess && !state.hadFailure else {
                    state.pendingFinishWorkItem?.cancel()
                    state.progress.unpublish()
                    folderStates.removeValue(forKey: path)
                    continue
                }
                // 成功时才填满进度并启动 300ms 防抖注销
                state.progress.completedUnitCount = state.progress.totalUnitCount
                state.progress.setUserInfoObject(NSNumber(value: state.historicalCompletedFiles), forKey: .fileCompletedCountKey)
                
                let token = UUID()
                state.finishToken = token
                let work = DispatchWorkItem { [weak self] in
                    self?.finalizeUnpublish(folderPath: path, token: token)
                }
                state.pendingFinishWorkItem = work
                folderStates[path] = state
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
            } else {
                updateAggregatedUnits(for: &state)
                folderStates[path] = state
            }
        }
    }
    
    private func updateAggregatedUnits(for state: inout FolderState) {
        var activeTotal: Int64 = 0
        var activeCompleted: Int64 = 0
        var aggregateSpeed: Int64 = 0
        
        for item in state.activeItems.values {
            activeTotal += max(1, item.totalBytes)
            activeCompleted += min(max(0, item.completedBytes), max(0, max(1, item.totalBytes) - 1))
            aggregateSpeed += item.speedBytesPerSec
        }
        
        let total = state.historicalCompletedBytes + activeTotal
        let completed = state.historicalCompletedBytes + activeCompleted
        let totalUnits = total > 0 ? total : 100
        
        state.progress.totalUnitCount = totalUnits
        state.progress.completedUnitCount = min(max(completed, 0), max(0, totalUnits - 1))
        
        // 注入 Apple 官方 UserInfo 统计信息 (iCloud 原生体验)
        let totalItemsCount = state.activeItems.count + state.historicalCompletedFiles
        let completedItemsCount = state.historicalCompletedFiles
        state.progress.setUserInfoObject(NSNumber(value: max(totalItemsCount, 1)), forKey: .fileTotalCountKey)
        state.progress.setUserInfoObject(NSNumber(value: completedItemsCount), forKey: .fileCompletedCountKey)
        
        if aggregateSpeed > 0 {
            state.progress.setUserInfoObject(NSNumber(value: aggregateSpeed), forKey: .throughputKey)
            let remainingBytes = max(total - completed, 0)
            let eta = Double(remainingBytes) / Double(aggregateSpeed)
            state.progress.setUserInfoObject(NSNumber(value: eta), forKey: .estimatedTimeRemainingKey)
        }
    }
    
    private func finalizeUnpublish(folderPath: FolderKey, token: UUID) {
        lock.lock()
        defer { lock.unlock() }
        
        guard let state = folderStates[folderPath], state.finishToken == token, state.activeItems.isEmpty else {
            return
        }
        state.progress.unpublish()
        folderStates.removeValue(forKey: folderPath)
    }
    
    /// 解析从 fileURL 向上到 mountRootURL 之间的所有祖先文件夹 URL (支持跨字符集 Unicode 规范化比较)
    private func resolveAncestorDirectoryURLs(fileURL: URL, mountRootURL: URL) -> [URL] {
        var ancestors: [URL] = []
        var current = fileURL.deletingLastPathComponent().standardizedFileURL
        let root = mountRootURL.standardizedFileURL
        let rootPath = canonicalPath(for: root)
        
        while true {
            let currentPath = canonicalPath(for: current)
            // 严格后代判定（DEF-057）：hasPrefix(rootPath + "/") 带 "/" 边界，
            // 防兄弟挂载路径误判圈内（如 rootPath="/m/CD-Vault" 时 currentPath="/m/CD-VaultB" 不再误命中）。
            // currentPath == rootPath 保留根自身排除（rootPath 不以 "/" 结尾，hasPrefix(rootPath+"/") 对根自身为 false，需显式等值）；
            // currentPath == "/" 保留文件系统根兜底。
            if currentPath == rootPath || !currentPath.hasPrefix(rootPath + "/") || currentPath == "/" {
                break
            }
            ancestors.append(current)
            let parent = current.deletingLastPathComponent().standardizedFileURL
            if canonicalPath(for: parent) == currentPath { break }
            current = parent
        }
        return ancestors
    }
    
    private func canonicalPath(for url: URL) -> String {
        return url.standardizedFileURL.path.precomposedStringWithCanonicalMapping
    }
}
