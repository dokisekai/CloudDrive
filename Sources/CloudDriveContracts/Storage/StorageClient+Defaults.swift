import Foundation
import os.log

// DEF-076: CloudDriveContracts（Layer 0）无 Logger 依赖，默认实现错误留痕使用系统 os.Logger。
private let storageDefaultsLogger = Logger(subsystem: "net.aabg.CloudDrive", category: "storage-defaults")

public extension StorageClient {
    public var supportsSourceScopedDirectoryMovePlan: Bool { false }
    var supportsManagedFileMovePhases: Bool { false }
    var supportsProductionVaultTrash: Bool { false }
    func createManagedMoveWrapperIfAbsent(path: String) async throws {
        throw StorageError.notSupported("Exclusive file-move wrapper creation is unavailable")
    }
    var externalCleanupStageUnused: Bool { false }
    func isExternalCleanupStageClear(path: String, knownUnusedByAcceptedDriver: Bool) async throws -> Bool {
        do { return try await currentResource(path: path) == nil }
        catch StorageError.notFound { return true }
        catch StorageError.serverError(let code, _) where code == 404 { return true }
    }
    func reserveManagedFileMovePlan(path: String, contents: Data) async throws -> String {
        guard supportsManagedFileMovePhases, !contents.isEmpty, contents.count <= 65536 else { throw StorageError.invalidOperation }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try contents.write(to: url)
        try await createDirectory(path: (path as NSString).deletingLastPathComponent)
        do { _ = try await uploadFile(localURL: url, to: path, mode: .createIfAbsent) { _ in } }
        catch {
            // Unique plan payload is the exact operation identity, not
            // arbitrary file data. Only a pinned, byte-equal plan may be reused.
            guard (error as? StorageError)?.isPreconditionFailure == true || StorageContentVerification.mayHaveCommitted(error) else { throw error }
        }
        guard let revision = try await settledStrongRevision(path: path)?.revision,
              try await verifyManagedFileMovePlan(path: path, contents: contents, expectedETag: revision) else {
            throw StorageError.indeterminateMutation("Managed move external plan ownership unverified")
        }
        return revision
    }
    func verifyManagedFileMovePlan(path: String, contents: Data, expectedETag: String) async throws -> Bool {
        guard supportsManagedFileMovePhases, let found = try await currentResource(path: path), !found.isDirectory,
              Int64(contents.count) == found.contentLength, contents.count <= 65536,
              ContentRevision.sameStrongETag(found.etag, expectedETag) else { return false }
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        let delivered = try await downloadFile(path: path, to: temp, expectedETag: expectedETag,
            maximumBytes: Int64(contents.count)) { _ in }
        let bytes = try Data(contentsOf: temp)
        return ContentRevision.sameStrongETag(delivered, expectedETag) && bytes == contents
    }
    func releaseManagedFileMovePlan(path: String, contents: Data, expectedETag: String) async throws {
        guard try await currentResource(path: path) != nil else { return }
        guard try await verifyManagedFileMovePlan(path: path, contents: contents, expectedETag: expectedETag) else {
            throw StorageError.indeterminateMutation("Managed move plan changed; retained")
        }
        try await delete(path: path, expectedETag: expectedETag)
    }
    func verifyAbandonedDirectoryPointer(path: String, directoryID: Data) async throws -> Bool { false }
    func prepareDirectoryPointerMove(from source: String, to destination: String, expectedETag: String,
                                     transactionPath: String) async throws {}

    func moveDirectoryPointer(from source: String, to destination: String, expectedETag: String,
                              transactionPath: String) async throws {
        _ = try await moveWithRevision(from: source, to: destination, expectedETag: expectedETag)
    }

    func finishDirectoryPointerMove(from source: String, to destination: String,
                                    transactionPath: String) async throws {}

    func removeEmptyDirectory(path: String, stagingPath: String) async throws {
        throw StorageError.notSupported("Safe empty directory removal is unavailable")
    }

    var requiresETagForUpdate: Bool { false }
    var requiresVersionedFileDelete: Bool { false }
    var requiresVerifiedDirectoryDeleteAdmission: Bool { false }
    var supportsStrongCollectionETag: Bool { false }
    var hasPathIndependentStrongContentRevision: Bool { false }
    var capabilities: StorageCapabilities { StorageCapabilities() }

    func retryAfter(for error: Error) -> TimeInterval? { StorageRetryAdvice.retryDelay(error) }
    var retryIdentity: String? { nil }
    func legacyAbsolutePathAmbiguous(_ path: String) -> Bool { false }
    func listDirectoryMetadata(path: String) async throws -> [StorageResource] { try await listDirectory(path: path) }
    func listDirectoryPhysicalMetadata(path: String) async throws -> [StorageResource] { try await listDirectoryMetadata(path: path) }

    func downloadRange(path: String, range: ClosedRange<Int64>) async throws -> Data {
        try await downloadRange(path: path, range: range, expectedETag: nil)
    }

    func downloadRange(path: String, range: ClosedRange<Int64>, expectedETag: String?) async throws -> Data {
        let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("storage_range_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempURL) }
        try await downloadFile(path: path, to: tempURL, progress: { _ in })
        guard let handle = try? FileHandle(forReadingFrom: tempURL) else {
            throw StorageError.notFound
        }
        defer { try? handle.close() }
        // DEF-076: clamp 前置 + UInt64 域 span 计算，规避负数 UInt64 转换与 Int64.max+1 溢出 trap（复用 DEF-002 范式）
        let clampedLower = Swift.max(0, range.lowerBound)
        let start = UInt64(clampedLower)
        try handle.seek(toOffset: start)
        let upper = UInt64(Swift.max(0, range.upperBound))
        let span = upper >= start ? (upper &- start) &+ 1 : 0
        let count = Int(clamping: span)
        return (try handle.read(upToCount: count)) ?? Data()
    }

    @discardableResult
    func downloadFile(path: String, to destinationURL: URL, expectedETag: String?, maximumBytes: Int64, progress: @escaping (Double) -> Void) async throws -> String? {
        try await downloadFile(path: path, to: destinationURL, expectedETag: expectedETag, progress: progress)
    }

    func moveWithRevision(from sourcePath: String, to destinationPath: String, expectedETag: String?) async throws -> String? {
        try await move(from: sourcePath, to: destinationPath, expectedETag: expectedETag)
        return nil
    }

    func copy(from sourcePath: String, to destinationPath: String, expectedETag: String?) async throws -> String? {
        // DEF-076: 透传 expectedETag 条件头——不再静默丢弃（AGENTS.md「远程写必须条件写」红线）。
        // expectedETag == nil → createIfAbsent（If-None-Match 新建语义，目标已存在抛 412）；
        // expectedETag != nil → replace（If-Match 条件替换语义，版本不匹配抛 412）。
        // 412 仍向上抛，由上层 fork 冲突副本。
        let destinationWriteMode: StorageWriteMode = expectedETag.map { .replace(expectedETag: $0) } ?? .createIfAbsent
        try await copy(from: sourcePath, to: destinationPath, destinationWriteMode: destinationWriteMode)
        return nil
    }

    func copyVerifiedSource(from sourcePath: String, to destinationPath: String, sourceETag: String?) async throws -> String? {
        // Native-copy adapters implement their own source-version operation.
        // Other backends use a verified snapshot and create-only destination.
        if capabilities.supportsServerSideCopy {
            return try await copy(from: sourcePath, to: destinationPath, expectedETag: sourceETag)
        }
        guard let resource = try await currentResource(path: sourcePath) else { throw StorageError.notFound }
        if resource.isDirectory {
            if let sourceETag, resource.etag != sourceETag { throw StorageError.serverError(statusCode: 412, message: "COPY source directory version changed") }
            return try await copy(from: sourcePath, to: destinationPath, expectedETag: nil)
        }
        let revision = try StorageContentVerification.mutationETag(sourceETag ?? resource.etag, required: requiresETagForUpdate)
        if let revision, resource.etag != revision { throw StorageError.serverError(statusCode: 412, message: "COPY source version changed") }
        let stage = FileManager.default.temporaryDirectory.appendingPathComponent("copy-pinned-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: stage) }
        let delivered = try await downloadFile(path: sourcePath, to: stage, expectedETag: revision, maximumBytes: resource.contentLength, progress: {_ in})
        if let revision, delivered != revision { throw StorageError.serverError(statusCode: 412, message: "COPY delivered revision changed") }
        return try await uploadFile(localURL: stage, to: destinationPath, mode: .createIfAbsent, progress: {_ in})
    }

    @discardableResult
    func uploadFile(localURL: URL, to remotePath: String, expectedETag: String?, progress: @escaping (Double) -> Void) async throws -> String? {
        if let etag = expectedETag {
            return try await uploadFile(localURL: localURL, to: remotePath, mode: .replace(expectedETag: etag), progress: progress)
        } else {
            return try await uploadFile(localURL: localURL, to: remotePath, mode: .forceOverwrite, progress: progress)
        }
    }

    @discardableResult
    func uploadFile(localURL: URL, to remotePath: String, mode: StorageWriteMode, progress: @escaping (Double) -> Void) async throws -> String? {
        switch mode {
        case .createIfAbsent:
            // DEF-076: 默认后端无原生 If-None-Match 能力，exists 检查为 fail-closed 兜底（412 向上抛）。
            // 后端原生支持 If-None-Match 时覆盖 uploadFile(mode:) 走原子条件写（无 TOCTOU 窗口），不触达本分支。
            // exists→upload 间存在固有 TOCTOU 窗口（无原生条件写后端限制）；移除 exists 会退化为静默覆盖，故保留守卫。
            if try await exists(path: remotePath) {
                throw StorageError.serverError(statusCode: 412, message: "Target already exists")
            }
            try await uploadFile(localURL: localURL, to: remotePath, progress: progress)
            return nil
        case .replace:
            throw StorageError.notSupported("Conditional replacement is not supported by this storage provider")
        case .forceOverwrite:
            try await uploadFile(localURL: localURL, to: remotePath, progress: progress)
            return nil
        }
    }

    func delete(path: String, expectedETag: String?) async throws {
        guard expectedETag == nil else {
            throw StorageError.notSupported("Conditional delete is not supported by this storage provider")
        }
        try await delete(path: path)
    }

    func move(from sourcePath: String, to destinationPath: String, expectedETag: String?) async throws {
        guard expectedETag == nil else {
            throw StorageError.notSupported("Conditional move is not supported by this storage provider")
        }
        try await move(from: sourcePath, to: destinationPath)
    }

    @discardableResult
    func downloadFile(path: String, to destinationURL: URL, expectedETag: String?, progress: @escaping (Double) -> Void) async throws -> String? {
        // Providers without revision-aware reads retain their original download behavior.
        // A caller must not treat this nil result as a verified editing baseline.
        try await downloadFile(path: path, to: destinationURL, progress: progress)
        return nil
    }

    /// Copy file or directory. If the backend does not provide a native server-side copy,
    /// a download-then-upload streaming fallback is performed.
    func copy(from sourcePath: String, to destinationPath: String) async throws {
        // DEF-076: 委托条件写内核——createIfAbsent（If-None-Match）单一守卫，消除冗余目标 exists 预检查 TOCTOU。
        try await copy(from: sourcePath, to: destinationPath, destinationWriteMode: .createIfAbsent)
    }

    /// 条件写感知的复制内核：`destinationWriteMode` 决定目标写入语义（If-None-Match 新建 / If-Match 条件替换）。
    /// DEF-076：以条件写（uploadFile(mode:)）替代「先 exists 检查后写入」TOCTOU——目标存在性由条件写单一守卫，
    /// 后端原生支持 If-None-Match/If-Match 时原子拒绝（无 TOCTOU 窗口）；默认后端经 uploadFile(mode:.createIfAbsent)
    /// exists 兜底 fail-closed。412 仍向上抛供上层 fork 冲突副本。
    fileprivate func copy(from sourcePath: String, to destinationPath: String, destinationWriteMode: StorageWriteMode) async throws {
        guard try await exists(path: sourcePath) else {
            throw StorageError.notFound
        }
        // DEF-076: 移除目标 exists 预检查（TOCTOU）——由 uploadFile(mode: destinationWriteMode) 条件写守卫。

        // 尝试列举确认是否为目录
        do {
            let children = try await listDirectory(path: sourcePath)
            // 源为目录：创建目标目录并递归复制其下子项
            try await createDirectory(path: destinationPath)
            for child in children {
                let childSourcePath = child.path
                let childName = child.displayName
                let childDestPath = destinationPath.hasSuffix("/") ? "\(destinationPath)\(childName)" : "\(destinationPath)/\(childName)"
                try await copy(from: childSourcePath, to: childDestPath)
            }
            return
        } catch {
            // DEF-076: 不 rethrow——listDirectory 失败表示源大概率是文件（不可列举，属预期的文件复制分支），
            // 亦可能为真实网络/权限错误；后者经 Logger.error 留痕供运维诊断，文件复制路径在此继续兜底。
            storageDefaultsLogger.error("copy listDirectory failed for \(sourcePath): \(error.localizedDescription); falling back to file copy")
        }
        
        // 文件复制：下载至临时文件，再按条件写模式上传至目标
        let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("clouddrive_copy_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempURL) }
        
        try await downloadFile(path: sourcePath, to: tempURL) { _ in }
        try await uploadFile(localURL: tempURL, to: destinationPath, mode: destinationWriteMode) { _ in }
    }
    
    /// 默认连接测试实现（尝试列出根目录）
    func testConnection() async throws -> Bool {
        do {
            _ = try await listDirectory(path: "/")
            return true
        } catch {
            return false
        }
    }

    /// REQ001-D.4.1 / G-C.3：默认探测实现返回 nil（fail-safe）。
    /// 禁用后端（S3/SMB/FTP/Pan123/Local）与无能力后端零适配——nil → 调用方按"远端不存在"处理，
    /// 回退为盲重置 committed 重发（AD-73②）。WebDAV 侧 HEAD 核对留后续协议面升级（见 impl-notes §3 R-2②）。
    func remoteFileProbe(path: String) async throws -> (size: Int64, etag: String?)? {
        return nil
    }

    /// Backends without revision-pinned, all-byte verification cannot prove an upload.
    /// In particular, synthesized ETags and size-only probes must not be promoted to proof.
    func verifyUploadedContent(localURL: URL, remotePath: String) async throws -> String? {
        return nil
    }

    /// The file at `path` once the server reports a strong revision for it.
    /// Apache mod_dav omits ETag from PUT responses and reports a weak one until
    /// the file's mtime is old enough. A weak ETag is never promoted; an absent
    /// file or a revision still weak after `limit` yields nil. This does not
    /// prove whose bytes the revision names.
    func settledStrongRevision(path: String, settlingFor limit: Duration = .seconds(5)) async throws
        -> (resource: StorageResource, revision: String)? {
        let deadline = ContinuousClock.now.advanced(by: limit)
        while true {
            guard let found = try await currentResource(path: path), !found.isDirectory else { return nil }
            if let revision = ContentRevision.canonicalStrongETag(found.etag) { return (found, revision) }
            guard ContinuousClock.now < deadline else { return nil }
            try await Task.sleep(for: .milliseconds(250))
        }
    }

    /// Create a new object and return the strong revision of exactly its bytes.
    /// A missing receipt is settled by byte-equal readback; the PUT is never repeated.
    func publishNewFileWithStrongRevision(localURL: URL, to remotePath: String) async throws -> String {
        let returned = try await uploadFile(localURL: localURL, to: remotePath, mode: .createIfAbsent, progress: { _ in })
        if let revision = ContentRevision.canonicalStrongETag(returned) { return revision }
        guard try await settledStrongRevision(path: remotePath) != nil,
              let proven = try await verifyUploadedContent(localURL: localURL, remotePath: remotePath),
              let revision = ContentRevision.canonicalStrongETag(proven) else {
            throw StorageError.indeterminateMutation("New object acknowledged without a verifiable strong revision")
        }
        return revision
    }
}
