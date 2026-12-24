//
//  PendingUploadFilterRegression.swift
//  CloudDriveCoreTests
//
//  Copyright (c) 2026 李彦君
//  https://github.com/dokisekai/CloudDrive
//
//  DEF-089 回归：hasPendingUpload 解码 SyncOperation + switch .upload/.encryptedUpload 过滤
//  （对齐 removePendingUploads:52-60 已解码风格）。旧实现 operation_json LIKE '%"upload"%' 字符串匹配
//  会把名称/路径含 "upload" 子串的非上传操作误判为待上传；本套件构造 upload/delete/move/createDirectory
//  混合行，断言只命中 upload 族。
//    T-1  .upload 行                         → hasPendingUpload==true（正向：upload 族命中）
//    T-2  .encryptedUpload 行                → hasPendingUpload==true（正向：encryptedUpload 族命中）
//    T-3  .delete 陷阱行（路径含 upload 子串）→ hasPendingUpload==false（旧 LIKE 会误判 true，解码过滤纠正）
//    T-4  .move 陷阱行（目标路径含 upload 子串）→ hasPendingUpload==false（路径子串陷阱）
//    T-5  .createDirectory 陷阱行（名称含 upload 子串）→ hasPendingUpload==false（名称子串陷阱）
//    T-6  混合：同 fileId 仅 delete 陷阱行时 false；追加 .upload 行后 true（多行共存族过滤仍命中 upload 族）
//
//  本套件按 DEF-089 工单要求**不注册**进 main.swift，仅随 CloudDriveCoreTests target 编译验证。
//

import Foundation
import CloudDriveContracts
import CloudDriveSync

private struct PendingUploadFilterFailure: Error, CustomStringConvertible {
    let description: String
}

/// DEF-089 回归入口（未注册进 main.swift，供定向调用/编译验证）。
public func runPendingUploadFilterRegressionTests() throws {
    var checks = 0
    func expect(_ value: Bool, _ description: String) throws {
        guard value else { throw PendingUploadFilterFailure(description: description) }
        checks += 1
        print("  ✅ [PendingUploadFilter] PASSED: \(description)")
    }

    print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("🗂  Running Pending Upload Filter Regressions (DEF-089)")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")

    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("CloudDrive-def089-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    // 每用例独立队列 db，避免同 fileId 跨用例污染。
    func makeQueue(_ label: String) -> OfflineSyncQueue {
        OfflineSyncQueue(queueURL: root.appendingPathComponent("\(label).db"))
    }

    // ── T-1：.upload 行 → hasPendingUpload==true ──
    let q1 = makeQueue("upload-pos")
    _ = try q1.enqueuePersistent(
        .upload(fileId: "/pos/upload.txt", localPath: "/tmp/upload-pos", remotePath: "/pos/upload.txt"))
    try expect(q1.hasPendingUpload(fileId: "/pos/upload.txt"),
               "T-1: .upload 行应被识别为待上传")

    // ── T-2：.encryptedUpload 行 → hasPendingUpload==true（upload 族）──
    let q2 = makeQueue("enc-pos")
    _ = try q2.enqueuePersistent(
        .encryptedUpload(fileId: "/pos/enc.bin", fileName: "enc.bin", parentId: "ROOT",
                         localPath: "/tmp/enc-pos", vaultId: "vault-def089"))
    try expect(q2.hasPendingUpload(fileId: "/pos/enc.bin"),
               "T-2: .encryptedUpload 行应被识别为待上传（upload 族）")

    // ── T-3：.delete 陷阱行（fileId/remotePath 含 "upload" 子串）→ false ──
    // 旧 LIKE '%"upload"%' 会命中 JSON 路径值里的 upload 子串误判 true；解码后 .delete 属 default → 不计。
    let q3 = makeQueue("delete-trap")
    _ = try q3.enqueuePersistent(
        .delete(fileId: "/upload-bin/dead.txt", remotePath: "/upload-bin/dead.txt"))
    try expect(!q3.hasPendingUpload(fileId: "/upload-bin/dead.txt"),
               "T-3: .delete 行（路径含 upload 子串）不应被识别为待上传（DEF-089 解码过滤纠正旧 LIKE 误判）")

    // ── T-4：.move 陷阱行（targetRemotePath 含 "upload" 子串）→ false ──
    let q4 = makeQueue("move-trap")
    _ = try q4.enqueuePersistent(
        .move(itemId: "/move-trap", sourceRemotePath: "/src.txt", targetRemotePath: "/upload-dest/x.txt"))
    try expect(!q4.hasPendingUpload(fileId: "/move-trap"),
               "T-4: .move 行（目标路径含 upload 子串）不应被识别为待上传")

    // ── T-5：.createDirectory 陷阱行（name 含 "upload" 子串）→ false ──
    let q5 = makeQueue("dir-trap")
    _ = try q5.enqueuePersistent(
        .createDirectory(directoryId: "/dir-trap", name: "upload-folder", parentId: "ROOT",
                         remotePath: "/upload-folder"))
    try expect(!q5.hasPendingUpload(fileId: "/dir-trap"),
               "T-5: .createDirectory 行（名称含 upload 子串）不应被识别为待上传")

    // ── T-6：混合——同 fileId 仅 delete 陷阱行时 false；追加 .upload 行后 true ──
    let q6 = makeQueue("mix")
    _ = try q6.enqueuePersistent(
        .delete(fileId: "/mix/x.txt", remotePath: "/upload-mix/x.txt"))
    try expect(!q6.hasPendingUpload(fileId: "/mix/x.txt"),
               "T-6a: 同 fileId 仅 .delete 陷阱行 → false")
    _ = try q6.enqueuePersistent(
        .upload(fileId: "/mix/x.txt", localPath: "/tmp/mix-upload", remotePath: "/upload-mix/x.txt"))
    try expect(q6.hasPendingUpload(fileId: "/mix/x.txt"),
               "T-6b: 同 fileId 追加 .upload 行后 → true（多行共存时族过滤仍命中 upload 族）")

    print("✅ Pending Upload Filter regressions: \(checks) checks — .upload/.encryptedUpload 命中，delete/move/createDirectory 子串陷阱不误判")
}
