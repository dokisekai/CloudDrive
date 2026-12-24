import Foundation

public protocol StorageClient: AnyObject {
    /// 存储源传输能力与特性（显式提供统一抽象接口，支持断点续传、秒传与大小约束自动判断）
    var capabilities: StorageCapabilities { get }

    /// 是否在替换更新已有文件时要求必须携带保存的 ETag（如 WebDAV 避免盲覆盖）
    var requiresETagForUpdate: Bool { get }

    /// Explicit driver contract: file DELETE requires the previously accepted
    /// strong revision. This is independent of conditional PUT capability.
    var requiresVersionedFileDelete: Bool { get }
    /// A standard writable backend must authenticate the physical tree before
    /// accepting settled recursive encrypted deletion. Synthetic adapters and
    /// legacy non-standard backends retain their explicit legacy contract.
    var requiresVerifiedDirectoryDeleteAdmission: Bool { get }

    /// 后端是否保证目录/集合返回强 ETag（RFC 4918 §8.6 集合 ETag 可选，默认 false）。
    var supportsStrongCollectionETag: Bool { get }
    /// True only when file revision is a cryptographic digest of the same bytes
    /// independent of path. Ordinary opaque HTTP/S3 ETags do not qualify.
    var hasPathIndependentStrongContentRevision: Bool { get }
    /// Every pointer move first persists an exclusive source-scoped remote plan.
    var supportsSourceScopedDirectoryMovePlan: Bool { get }
    /// Phased file migration uses conditional publication and exact external
    /// plan ownership, not a claim of global atomicity across other clients.
    var supportsManagedFileMovePhases: Bool { get }
    /// Explicit backend qualification for the separately gated encrypted Trash release.
    var supportsProductionVaultTrash: Bool { get }
    func reserveManagedFileMovePlan(path: String, contents: Data) async throws -> String
    func verifyManagedFileMovePlan(path: String, contents: Data, expectedETag: String) async throws -> Bool
    func releaseManagedFileMovePlan(path: String, contents: Data, expectedETag: String) async throws
    func createManagedMoveWrapperIfAbsent(path: String) async throws
    /// Check the backend's actual empty-wrapper cleanup staging area. Native
    /// rmdir never uses the synthetic stage argument; this is not logical HEAD.
    var externalCleanupStageUnused: Bool { get }
    func isExternalCleanupStageClear(path: String, knownUnusedByAcceptedDriver: Bool) async throws -> Bool
    /// Verify the original small directory pointer under the backend's existing
    /// mutation lease. Default false: a backend without proof cannot recover an
    /// orphaned pending move by merely observing the same path.
    func verifyAbandonedDirectoryPointer(path: String, directoryID: Data) async throws -> Bool


    /// 从后端错误中提取服务端建议的退避秒数（如 429 Retry-After 或网盘限流提示）。
    /// 上层同步回放统一经此能力读取，禁止直接依赖具体驱动的错误映射类型。
    func retryAfter(for error: Error) -> TimeInterval?
    var retryIdentity: String? { get }
    func legacyAbsolutePathAmbiguous(_ path: String) -> Bool

    /// 列出目录内容
    func listDirectory(path: String) async throws -> [StorageResource]
    /// Metadata-only browse; no content hashing unless required by the backend.
    func listDirectoryMetadata(path: String) async throws -> [StorageResource]
    /// For mutation proofs: list every physical child, including reserved
    /// transaction artifacts and unknown sidecars. Never use a filtered UI view.
    func listDirectoryPhysicalMetadata(path: String) async throws -> [StorageResource]

    /// Fetch one exact remote resource for revision-pinned verification.
    /// The default implementation falls back to an unambiguous parent listing.
    func currentResource(path: String) async throws -> StorageResource?
    
    /// 下载文件
    func downloadFile(path: String, to destinationURL: URL, progress: @escaping (Double) -> Void) async throws
    
    /// 下载指定字节范围 (HTTP Range)
    func downloadRange(path: String, range: ClosedRange<Int64>) async throws -> Data
    func downloadRange(path: String, range: ClosedRange<Int64>, expectedETag: String?) async throws -> Data
    
    /// 上传文件
    func uploadFile(localURL: URL, to remotePath: String, progress: @escaping (Double) -> Void) async throws

    /// Conditional replacement. The returned ETag belongs to the bytes committed by this request.
    @discardableResult
    func uploadFile(localURL: URL, to remotePath: String, expectedETag: String?, progress: @escaping (Double) -> Void) async throws -> String?

    /// Upload file with explicit conditional mode.
    @discardableResult
    func uploadFile(localURL: URL, to remotePath: String, mode: StorageWriteMode, progress: @escaping (Double) -> Void) async throws -> String?

    /// Fetch a specific remote revision and return the revision delivered by the response.
    @discardableResult
    func downloadFile(path: String, to destinationURL: URL, expectedETag: String?, progress: @escaping (Double) -> Void) async throws -> String?
    func downloadFile(path: String, to destinationURL: URL, expectedETag: String?, maximumBytes: Int64, progress: @escaping (Double) -> Void) async throws -> String?
    
    /// 创建目录
    func createDirectory(path: String) async throws
    
    /// 删除文件或目录
    func delete(path: String) async throws

    /// 删除文件或目录（带版本约束）
    func delete(path: String, expectedETag: String?) async throws
    
    /// 移动/重命名
    func move(from sourcePath: String, to destinationPath: String) async throws

    /// 移动/重命名（带源版本约束）
    func moveWithRevision(from sourcePath: String, to destinationPath: String, expectedETag: String?) async throws -> String?
    func move(from sourcePath: String, to destinationPath: String, expectedETag: String?) async throws
    
    /// Move one small, version-pinned Cryptomator directory pointer. Object
    /// stores may override this to serialize copy/delete with a recoverable
    /// external lease. No content directory or its descendants are moved.
    /// Reserve a recovery-capable transaction before creating the destination
    /// wrapper. Atomic transports may implement this as a no-op.
    func prepareDirectoryPointerMove(from source: String, to destination: String, expectedETag: String,
                                     transactionPath: String) async throws
    func moveDirectoryPointer(from source: String, to destination: String, expectedETag: String,
                              transactionPath: String) async throws
    /// Retire only the owned directory-pointer transaction after both sides
    /// have been verified. Atomic file movers need no lease.
    func finishDirectoryPointerMove(from source: String, to destination: String,
                                    transactionPath: String) async throws
    /// Remove an empty wrapper without recursively deleting concurrent data.
    /// A backend may use a unique, external staging collection for proof.
    func removeEmptyDirectory(path: String, stagingPath: String) async throws

    /// Copy file or directory
    func copy(from sourcePath: String, to destinationPath: String) async throws
    func copy(from sourcePath: String, to destinationPath: String, expectedETag: String?) async throws -> String?
    /// Copy a verified source to a new destination, without interpreting a source
    /// revision as a destination replacement token.
    func copyVerifiedSource(from sourcePath: String, to destinationPath: String, sourceETag: String?) async throws -> String?
    
    /// 检查路径是否存在
    func exists(path: String) async throws -> Bool

    /// 远端文件探测（轻量元信息核对，供崩溃恢复补交成功判断）。
    /// 返回 (size, etag)；远端不存在返回 nil。后端无能力时默认实现返回 nil（fail-safe，AD-73②）。
    /// REQ001-D.4.1 / G-C.3 第二环：sending→committed 崩溃恢复逐行 HEAD/meta 核对专用。
    func remoteFileProbe(path: String) async throws -> (size: Int64, etag: String?)?

    /// Prove that one strong remote revision contains every byte of the accepted local file.
    /// Nil means the backend cannot provide that proof; metadata alone is never sufficient.
    func verifyUploadedContent(localURL: URL, remotePath: String) async throws -> String?

    /// 测试连接有效性
    func testConnection() async throws -> Bool
}
