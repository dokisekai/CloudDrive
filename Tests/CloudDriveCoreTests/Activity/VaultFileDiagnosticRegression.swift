import Foundation
import CloudDriveContracts
import CloudDriveCore
import CloudDriveSupport

func runVaultFileDiagnosticRegressionTests() throws {
    let diag = VaultFileDiagnostic(
        fileId: "file_ABC123",
        displayName: "report.pdf",
        isDirectory: false,
        isEncryptedVault: true,
        cleartextPath: "/工作文档/report.pdf",
        remoteCipherPath: "/d/AB/CDEF/SHA1.c9s/contents.c9r",
        isShortenedName: true,
        isCachedLocally: true,
        size: 1024,
        etag: "\"etag-1\"",
        syncStatus: .synced,
        lastErrorMessage: nil
    )

    precondition(diag.id == "file_ABC123")
    precondition(diag.isEncryptedVault == true)
    precondition(diag.isShortenedName == true)
    precondition(diag.cleartextPath == "/工作文档/report.pdf")
    precondition(diag.remoteCipherPath == "/d/AB/CDEF/SHA1.c9s/contents.c9r")
    precondition(diag.etag == "\"etag-1\"")

    // 验证不存在的 itemId 严格报错而非返回伪造空对象
    let vfs = VirtualFileSystem()
    var threwNotFound = false
    do {
        _ = try vfs.inspectFileDiagnostic(itemId: "non-existent-\(UUID().uuidString)")
    } catch {
        threwNotFound = true
    }
    precondition(threwNotFound, "inspectFileDiagnostic must fail closed on missing item")

    let auditLine = OperationAuditLog.format(
        op: .upload,
        file: "report.pdf",
        path: "/工作文档/report.pdf",
        crypto: "ENCRYPTED(.c9s)",
        result: .ok,
        cache: "HIT",
        remote: "/d/AB/CDEF/SHA1.c9s/contents.c9r",
        detail: "cached=true"
    )
    precondition(auditLine == "[OPS] op=UPLOAD file=\"report.pdf\" path=\"/工作文档/report.pdf\" crypto=ENCRYPTED(.c9s) cache=HIT result=OK remote=\"/d/AB/CDEF/SHA1.c9s/contents.c9r\" detail=\"cached=true\"",
                 "Unexpected audit line: \(auditLine)")

    print("✅ VaultFileDiagnostic regression tests passed")
}
