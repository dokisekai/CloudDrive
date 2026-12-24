import Foundation
@testable import CloudDriveSync
import CloudDriveContracts

// DEF-224 回归：规格悖反族·isConflict 分类（sync-spec §2.2/§4.2 状态机）
//
// 背景：SyncService+Execution.swift 两处客户端 pre-check 失败曾合成 serverError(412)：
//   L276 delete 目标不明（requiresETagForUpdate && metadata == nil）
//   L340 move 无基线（requiresETagForUpdate && item.expectedETag == nil）
// 这两处均无远端条件写响应——sync-spec §4.2 要求 412 必须源自远端 If-Match/If-None-Match
// 不满足。伪 412 经 isConflict(:26 code==412→true) 误归 .conflict 路径（WALExecution:213 /
// Replay:95 → syncStatus=.conflict → C.4.2 autoFork），但本场景无远端新版本可分叉，autoFork
// download 失败留孤儿副本（spec §4.2 ②「下载当前远端新版本」前置不可达）。改抛
// indeterminateMutation（先例 :295/:317）→ isConflict=false 不进 .conflict，
// isPermanentError(:74)=true → fail-closed 用户决议。
//
// 选型：复用既有 StorageError.indeterminateMutation(String)，不加新 case。
//   ① 已存在（StorageError.swift L13）；isConflict 三分支（conflictDetected /
//      serverError(412) / WebDAVError.serverError(412)）均不匹配它→天然不进 .conflict；
//   ② isPermanentError(:74) 已将其归为永久失败→fail-closed（FileProviderErrorMapper L40
//      → NSFileProviderError(.cannotSynchronize)）；
//   ③ 同文件 :295/:317 已为先例形态（"Directory DELETE must be checked before retrying"）；
//   ④ 加新 case 须改 StorageError.swift 定义+errorDescription / isPermanentError /
//      FileProviderErrorMapper / StorageContentVerification 四处，超出范围锁定。
//      复用零新增符号、最小改动、与先例一致。
//
// 断言（含防恒真对照）：
//   T-1  indeterminateMutation 不被 isConflict 判为冲突（false）——合成路径不进 .conflict。
//   T-2  indeterminateMutation 被 isPermanentError 判为永久（true）——fail-closed 实证。
//   T-3  静态守卫：「Unknown deletion target」已迁移至 indeterminateMutation，不再与
//        serverError(statusCode: 412 同行。
//   T-4  静态守卫：「Move has no verified remote revision」已迁移至 indeterminateMutation，
//        不再与 serverError(statusCode: 412 同行。
//   T-5  静态守卫：两处 DEF-224 注释存在（防回退为伪 412）。
//   T-6  防恒真对照：真实远端 412（serverError(412)）仍被 isConflict 判为冲突——证明修复
//        未误伤 spec §4.2 真实冲突分叉路径（DEF-028 既设语义保留）。

private enum IndeterminateMutationTestFailure: Error { case assertion(String) }

/// 读取同仓库源码文件全文（静态守卫用）。
private func sourceOf(_ relativePath: String) -> String? {
    let path = #file.replacingOccurrences(of: "Tests/CloudDriveCoreTests/Sync/IndeterminateMutationRegression.swift", with: relativePath)
    return try? String(contentsOfFile: path, encoding: .utf8)
}

public func runIndeterminateMutationRegressionTests() async throws {
    print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("🛡️ Running Indeterminate Mutation Regressions (DEF-224)")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")

    func require(_ value: Bool, _ message: String) throws {
        if value {
            print("  ✅ [IndeterminateMutation] PASSED: \(message)")
        } else {
            print("  ❌ [IndeterminateMutation] FAILED: \(message)")
            throw IndeterminateMutationTestFailure.assertion(message)
        }
    }

    // ─────────────────────────────────────────────────────────────────
    // T-1：indeterminateMutation 不被 isConflict 判为冲突（false）——合成路径不进 .conflict。
    // ─────────────────────────────────────────────────────────────────
    do {
        print("  ▶ T-1: isConflict(indeterminateMutation) == false (synthesized path does NOT enter .conflict)")
        let deleteSynth = StorageError.indeterminateMutation("Unknown deletion target cannot be safely classified")
        try require(!SyncService.isConflict(deleteSynth), "T-1 isConflict(indeterminateMutation:delete) is false")
        let moveSynth = StorageError.indeterminateMutation("Move has no verified remote revision")
        try require(!SyncService.isConflict(moveSynth), "T-1 isConflict(indeterminateMutation:move) is false")
    }

    // ─────────────────────────────────────────────────────────────────
    // T-2：indeterminateMutation 被 isPermanentError 判为永久（true）→ fail-closed 用户决议。
    // ─────────────────────────────────────────────────────────────────
    do {
        print("  ▶ T-2: isPermanentError(indeterminateMutation) == true (fail-closed, surfaced to user)")
        let synthesized = StorageError.indeterminateMutation("Unknown deletion target cannot be safely classified")
        try require(SyncService.isPermanentError(synthesized, retryCount: 0), "T-2 isPermanentError(indeterminateMutation) is true at retryCount=0")
    }

    // ─────────────────────────────────────────────────────────────────
    // T-3：静态守卫——「Unknown deletion target」已迁移至 indeterminateMutation，
    //      不再以伪 412 形态出现（serverError(statusCode: 412, message: <该串>)）。
    // ─────────────────────────────────────────────────────────────────
    do {
        print("  ▶ T-3: 'Unknown deletion target' migrated off serverError(412) to indeterminateMutation")
        let src = sourceOf("Sources/CloudDriveSync/SyncService+Execution.swift") ?? ""
        try require(!src.isEmpty, "T-3 source file readable")
        try require(src.contains("indeterminateMutation(\"Unknown deletion target cannot be safely classified\")"),
            "T-3 'Unknown deletion target' present on indeterminateMutation line")
        try require(!src.contains("serverError(statusCode: 412, message: \"Unknown deletion target cannot be safely classified\")"),
            "T-3 'Unknown deletion target' no longer synthesized as serverError(412)")
    }

    // ─────────────────────────────────────────────────────────────────
    // T-4：静态守卫——「Move has no verified remote revision」已迁移至 indeterminateMutation，
    //      不再以伪 412 形态出现。
    // ─────────────────────────────────────────────────────────────────
    do {
        print("  ▶ T-4: 'Move has no verified remote revision' migrated off serverError(412) to indeterminateMutation")
        let src = sourceOf("Sources/CloudDriveSync/SyncService+Execution.swift") ?? ""
        try require(!src.isEmpty, "T-4 source file readable")
        try require(src.contains("indeterminateMutation(\"Move has no verified remote revision\")"),
            "T-4 'Move has no verified remote revision' present on indeterminateMutation line")
        try require(!src.contains("serverError(statusCode: 412, message: \"Move has no verified remote revision\")"),
            "T-4 'Move has no verified remote revision' no longer synthesized as serverError(412)")
    }

    // ─────────────────────────────────────────────────────────────────
    // T-5：静态守卫——两处 DEF-224 注释存在（防回退为伪 412）。
    // ─────────────────────────────────────────────────────────────────
    do {
        print("  ▶ T-5: DEF-224 annotations present at both synthesis sites (anti-regression)")
        let src = sourceOf("Sources/CloudDriveSync/SyncService+Execution.swift") ?? ""
        try require(!src.isEmpty, "T-5 source file readable")
        let defCount = src.components(separatedBy: "// DEF-224").count - 1
        try require(defCount >= 2, "T-5 at least 2 DEF-224 annotations (found \(defCount))")
    }

    // ─────────────────────────────────────────────────────────────────
    // T-6：防恒真对照——真实远端 412（serverError(412)）仍被 isConflict 判为冲突。
    // 证明 DEF-224 修复未误伤 spec §4.2 真实冲突分叉路径（DEF-028 既设语义保留），
    // 即 isConflict 判定逻辑本身有效（非恒真 false）。
    // ─────────────────────────────────────────────────────────────────
    do {
        print("  ▶ T-6: isConflict(serverError(412)) == true (real remote 412 conflict path preserved)")
        let realConflict = StorageError.serverError(statusCode: 412, message: "If-Match failed on remote")
        try require(SyncService.isConflict(realConflict), "T-6 isConflict(serverError(412)) still true (real conflict preserved)")
    }

    print("  🎉 Indeterminate Mutation Regressions: all checks passed")
}
