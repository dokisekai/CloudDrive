//
//  FileProviderErrorMapper.swift
//  CloudDriveFileProvider
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  底层错误向系统 NSFileProviderError 的跨域转译器
//

import Foundation
import FileProvider
import CloudDriveCore
import CloudDriveSupport

/// A typed record for one Finder request. Incremental ranges share a single
/// record per fetch; raw paths, request URLs and underlying messages stay out.
struct FinderReadAudit {
    enum Mode: String { case full, partial }
    enum Phase: String { case prepare, localLookup, localRead, remoteRead, handoff }
    let mode: Mode
    let vaultId: String
    let traceId = OperationAuditLog.newTraceId()
    let startedAt = CFAbsoluteTimeGetCurrent()
    var crypto = "-"
    var phase: Phase = .prepare
    var cache: String?
    // DEF-188：失败行的 item 标识。成功路径早已带 item.name/parentId/remotePath，
    // 失败路径却硬写 "-"，导致「哪个文件读不了」完全不可知。此处沿用成功路径的同一
    // 取值口径（file=系统 display name、path=parentId、remote=远端路径），不新增泄露面。
    var itemName = "-"
    var parentID = "-"
    var remotePath = "-"

    var durationMs: Int { Int(max(0, (CFAbsoluteTimeGetCurrent() - startedAt) * 1000)) }

    /// 绑定 item 标识（在拿到 item 后调用一次）。远端名在本项目为密文态，
    /// 与成功路径记录口径一致；空值退化为 "-" 保持既有列宽形态。
    mutating func bind(itemName name: String?, parentID pid: String?, remotePath remote: String?) {
        if let name, !name.isEmpty { itemName = name }
        if let pid, !pid.isEmpty { parentID = pid }
        if let remote, !remote.isEmpty { remotePath = remote }
    }

    func recordPartialSuccess(size: Int) {
        guard mode == .partial else { return }
        OperationAuditLog.record(op: .download, file: itemName, path: parentID, crypto: crypto,
                                 result: .ok, cache: cache, remote: remotePath,
                                 detail: "source=appex mode=partial size=\(size)",
                                 traceId: traceId, vaultId: vaultId, durationMs: durationMs)
    }
}

/// Record only fixed, actionable categories; never persist raw errors from the Finder request.
func recordFinderDownloadFailure(_ error: Error, mapped: Error, audit: FinderReadAudit) {
    let underlying = error as NSError
    let system = mapped as NSError
    func isCancellation(_ value: NSError) -> Bool {
        (value.domain == NSURLErrorDomain && value.code == NSURLErrorCancelled)
            || (value.domain == NSCocoaErrorDomain && value.code == CocoaError.userCancelled.rawValue)
    }
    guard !(error is CancellationError), !Task.isCancelled,
          !isCancellation(underlying), !isCancellation(system) else {
        OperationAuditLog.record(op: .download, file: audit.itemName, path: audit.parentID,
                                 crypto: audit.crypto, result: .skip, cache: audit.cache,
                                 remote: audit.remotePath,
                                 detail: "source=appex mode=\(audit.mode.rawValue) phase=\(audit.phase.rawValue) reason=cancelled",
                                 traceId: audit.traceId, vaultId: audit.vaultId, durationMs: audit.durationMs)
        return
    }

    let kind: FinderDownloadIncident.Kind
    if let storage = error as? StorageError {
        switch storage {
        case .serverError(429, _): kind = .rateLimited
        case .serverError(408, _), .serverError(504, _): kind = .timedOut
        case .authenticationFailed, .serverError(401, _): kind = .authentication
        case .permissionDenied, .serverError(403, _): kind = .permission
        case .networkError(let detail):
            // Some drivers wrap URLError as a string. Use it only for local categorization.
            let hint = detail.lowercased()
            kind = hint.contains("timed out") || hint.contains("timeout") || hint.contains("超时") ? .timedOut : .network
        default: kind = (mapped as? NSFileProviderError)?.code == .versionNoLongerAvailable ? .revision : .unknown
        }
    } else if let webdav = error as? WebDAVError {
        // WebDAV 客户端错误不经 StorageError 映射直达本层（加密下载链路透传）。
        // 不识别则 WebDAV 5xx/429 在审计里只留 reason=unknown，无法与服务端错误区分。
        switch webdav {
        case .serverError(let status) where status == 429: kind = .rateLimited
        case .serverError(let status) where status == 408 || status == 504: kind = .timedOut
        case .serverError(let status) where status == 401 || status == 403: kind = .authentication
        case .serverError: kind = .unknown
        case .authenticationFailed: kind = .authentication
        case .notConnectedToInternet, .timeout: kind = .network
        default: kind = .unknown
        }
    } else if let url = error as? URLError {
        kind = url.code == .timedOut ? .timedOut : .network
    } else if let vfs = error as? VFSError {
        switch vfs {
        case .vaultLocked, .invalidPassword: kind = .vaultLocked
        case .authenticationFailed: kind = .authentication
        case .networkError: kind = .network
        default: kind = .unknown
        }
    } else {
        switch (mapped as? NSFileProviderError)?.code {
        case .notAuthenticated: kind = .authentication
        case .versionNoLongerAvailable: kind = .revision
        default: kind = .unknown
        }
    }
    FinderDownloadIncident.record(kind)

    let providerError = mapped as? NSFileProviderError
    let reason: String
    if kind == .unknown, providerError?.code == .noSuchItem {
        reason = "notFound"
    } else if kind == .unknown, underlying.domain == NSCocoaErrorDomain || underlying.domain == NSPOSIXErrorDomain {
        reason = "localIO"
    } else {
        reason = kind.rawValue
    }
    // A 429 can represent local enforcement of a server cooldown rather
    // than an HTTP response to this particular attempt. Record the status
    // as surfaced by storage, not as proof that a new request was sent.
    var storageStatus: Int?
    var storageDetail = ""
    // WebDAV 路径的错误以 WebDAVError.serverError(Int) 形态到达（无 message），
    // StorageError 路径带 message。两条都要认，否则 WebDAV 5xx 只留 finderCode。
    if let webdav = error as? WebDAVError {
        switch webdav {
        case .serverError(let status):
            storageStatus = status
            storageDetail = " webdav=serverError(\(status))"
        case .notConnectedToInternet:
            storageDetail = " webdav=notConnectedToInternet"
        case .timeout:
            storageDetail = " webdav=timeout"
        case .authenticationFailed:
            storageDetail = " webdav=authenticationFailed"
        case .invalidResponse:
            storageDetail = " webdav=invalidResponse"
        case .fileNotFound, .notConfigured, .invalidPath, .parseError:
            storageDetail = ""
        }
    } else if case .serverError(let status, _) = error as? StorageError {
        storageStatus = status
    }
    let providerCode = providerError.map { " finderCode=\($0.code.rawValue)" } ?? ""
    OperationAuditLog.record(op: .download, file: audit.itemName, path: audit.parentID, crypto: audit.crypto,
                             result: .fail, cache: audit.cache, remote: audit.remotePath,
                             detail: "source=appex mode=\(audit.mode.rawValue) phase=\(audit.phase.rawValue) reason=\(reason)\(providerCode)\(storageDetail)",
                             traceId: audit.traceId, vaultId: audit.vaultId,
                             httpStatus: storageStatus, durationMs: audit.durationMs)
}

/// Maps underlying errors to system expected NSFileProviderError
func mapToFileProviderError(_ error: Error) -> NSFileProviderError {
    mapToFileProviderError(error, logUnderlyingError: true)
}

func mapToFileProviderError(_ error: Error, logUnderlyingError: Bool) -> NSFileProviderError {
    if let fpError = error as? NSFileProviderError {
        if fpError.code == .noSuchItem {
            logInfo(.fileOps, "ℹ️ FileProvider: Item not found (-1005): \(fpError.localizedDescription)")
        } else {
            logWarning(.fileOps, "⚠️ FileProvider: Passing through NSFileProviderError code=\(fpError.code.rawValue): \(fpError.localizedDescription)")
        }
        return fpError
    }

    if let trash = error as? VaultTrashError {
        switch trash {
        case .destinationConflict: return NSFileProviderError(.filenameCollision)
        case .invalidTransition, .invalidRecord: return NSFileProviderError(.deletionRejected)
        case .conflictingIntent, .uncertainObject, .relocationProof: return NSFileProviderError(.cannotSynchronize)
        }
    }
    if error is VaultSystemAreaError { return NSFileProviderError(.cannotSynchronize) }

    if let identityError = error as? ItemIdentityError {
        // 别名退役/未映射是重命名与上传 rekey 后的正常生命周期现象，按 info 记录避免误报为上传失败
        logInfo(.fileOps, "ℹ️ FileProvider: Retired/unmapped item identifier (\(identityError)) → .noSuchItem")
        return NSFileProviderError(.noSuchItem)
    }

    logInfo(.fileOps, "🔄 FileProvider: Mapping error to NSFileProviderError")
    if logUnderlyingError { logError(.fileOps, "Error: \(error)") }
    
    if let urlError = error as? URLError {
        switch urlError.code {
        case .notConnectedToInternet, .timedOut, .cannotFindHost, .cannotConnectToHost, .networkConnectionLost:
            return NSFileProviderError(.serverUnreachable)
        default:
            return NSFileProviderError(.serverUnreachable)
        }
    }
    
    // A raw storage/VFS/crypto failure may concern an auxiliary object, parent,
    // missing cache or unavailable vault. Only explicit logical identity absence
    // above (or a verified lookup) may report noSuchItem to Finder.
    if let storageError = error as? StorageError {
        switch storageError {
        case .notConfigured: return NSFileProviderError(.serverUnreachable)
        case .notFound: return NSFileProviderError(.cannotSynchronize)
        case .invalidOperation: return NSFileProviderError(.filenameCollision)
        case .fileSystemError: return NSFileProviderError(.serverUnreachable)
        case .permissionDenied, .authenticationFailed: return NSFileProviderError(.notAuthenticated)
        case .indeterminateMutation: return NSFileProviderError(.cannotSynchronize)
        case .networkError: return NSFileProviderError(.serverUnreachable)
        case .serverError(let statusCode, _):
            if statusCode == 404 { return NSFileProviderError(.cannotSynchronize) }
            if statusCode == 401 || statusCode == 403 { return NSFileProviderError(.notAuthenticated) }
            if statusCode == 412 { return NSFileProviderError(.filenameCollision) }
            return NSFileProviderError(.serverUnreachable)
        // Unsupported/disabled storage does not prove that any item was deleted.
        // Returning noSuchItem here removes existing Finder placeholders, even offline.
        case .notSupported: return NSFileProviderError(.serverUnreachable)
        @unknown default: return NSFileProviderError(.serverUnreachable)
        }
    }
    
    if let vfsError = error as? VFSError {
        switch vfsError {
        case .vaultLocked, .invalidPassword: return NSFileProviderError(.notAuthenticated)
        case .parentNotFound, .fileNotFound, .itemNotFound, .invalidPath: return NSFileProviderError(.cannotSynchronize)
        case .vaultNotFound: return NSFileProviderError(.serverUnreachable)
        case .encryptionFailed, .decryptionFailed, .directoryCreationFailed: return NSFileProviderError(.serverUnreachable)
        case .fileOperationFailed(let msg):
            if msg.contains("412") || msg.contains("collision") || msg.contains("invalidOperation") {
                return NSFileProviderError(.filenameCollision)
            }
            return NSFileProviderError(.serverUnreachable)
        case .databaseError(let message):
            let lower = message.lowercased()
            if lower.contains("busy") || lower.contains("locked") {
                return NSFileProviderError(.serverUnreachable)
            }
            return NSFileProviderError(.cannotSynchronize)
        case .networkError: return NSFileProviderError(.serverUnreachable)
        case .authenticationFailed: return NSFileProviderError(.notAuthenticated)
        case .storageNotConfigured: return NSFileProviderError(.serverUnreachable)
        case .vaultAlreadyExists: return NSFileProviderError(.filenameCollision)
        @unknown default: return NSFileProviderError(.serverUnreachable)
        }
    }
    
    if let cryptoError = error as? CryptomatorError {
        switch cryptoError {
        case .notFound: return NSFileProviderError(.cannotSynchronize)
        case .networkError: return NSFileProviderError(.serverUnreachable)
        case .invalidDirId, .invalidCiphertextName, .corruptedVault: return NSFileProviderError(.serverUnreachable)
        @unknown default: return NSFileProviderError(.serverUnreachable)
        }
    }
    
    let errorString = String(describing: error)
    if errorString.contains("notConnectedToInternet") || errorString.contains("timeout") || errorString.contains("timedOut") {
        return NSFileProviderError(.serverUnreachable)
    }
    
    return NSFileProviderError(.serverUnreachable)
}
