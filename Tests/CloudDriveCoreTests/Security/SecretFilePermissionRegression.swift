import Foundation
import CloudDriveSupport

// DEF-157 回归：日志落盘文件显式 0600 权限（明文机密通道族·纵深防御）
//
// 缺陷（DEF-153 分析 §2.1 + R-3 增量发现 → AD-63③ 裁决登记）：
//   Logger.writeToFile 新建分支（Logger.swift L184 `data.write(to:logFile,options:[.atomic])`）
//   创建日志文件后未显式设权限位，仅靠日志目录 0700 + 进程 umask 兜底。umask 可被宿主环境
//   放宽（如 022→000），致落盘文件继承 0644 等宽松位，扩大日志通道（DEF-153 源头脱敏后仍属
//   敏感 adjacent 数据）的可读面。
//
// 修复：data.write 创建后显式 `setAttributes([.posixPermissions: 0o600], ofItemAtPath:)`，
//   与 VFSEncryption / DeletedPayloadBackupStore 的 0600 范式对齐。
//   本套件验证：①运行期——强制走新建分支写入后 stat 权限位 == 0600；②静态——源码 chmod 守卫在位。
//
// 范围注记：os_log %{public}@ 通道（Logger.swift L102）已由 AD-176 裁决文档化保留
//   （L108-111 注释钉死），不在本任务范围；本套件仅覆盖落盘文件权限位。
//
// 注册状态：未注册进 main.swift（DEF-157 验收口径 = 所属 target + TestsRunner 编译绿）；
//   需手动调用 runSecretFilePermissionRegressionTests() 执行。

private enum SecretFilePermissionTestFailure: Error { case assertion(String) }

/// 读取同 target 源码文件全文（静态源码守卫用，同 LogRedaction sourceOf 模式）。
private func secretFilePermSourceOf(_ relativePath: String) -> String {
    let path = #file.replacingOccurrences(of: "Tests/CloudDriveCoreTests/Security/SecretFilePermissionRegression.swift", with: relativePath)
    return (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
}

public func runSecretFilePermissionRegressionTests() throws {
    print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("🔒 Running Secret File Permission Regressions (DEF-157)")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")

    func require(_ value: Bool, _ message: String) throws {
        if value {
            print("  ✅ [SecretFilePerm] PASSED: \(message)")
        } else {
            print("  ❌ [SecretFilePerm] FAILED: \(message)")
            throw SecretFilePermissionTestFailure.assertion(message)
        }
    }

    // ─────────────────────────────────────────────────────────────────
    // T-1：运行期——强制走 writeToFile 新建分支（data.write）后 stat 权限位 == 0600
    //   写入经 Logger.shared.info → logQueue.async → writeToFile：目标文件不存在 → 走 L184
    //   data.write 创建分支 → DEF-157 chmod 0600。logQueue 为串行队列，写入后调
    //   getLogFilePath（logQueue.sync）作 barrier 等待异步写落地，再 stat。
    // ─────────────────────────────────────────────────────────────────
    do {
        print("  ▶ T-1: freshly-created log file posixPermissions == 0600 (DEF-157)")
        let category = Logger.Category.cache
        guard let logPath = Logger.shared.getLogFilePath(for: category) else {
            throw SecretFilePermissionTestFailure.assertion("T-1 getLogFilePath(.cache) 返回非 nil（init 已登记所有类别）")
        }
        // 强制走新建分支：删除既有文件（若存在），使下一次写入命中 data.write 创建路径。
        if FileManager.default.fileExists(atPath: logPath) {
            try? FileManager.default.removeItem(atPath: logPath)
        }
        try require(!FileManager.default.fileExists(atPath: logPath), "T-1 写入前目标日志文件不存在（强制新建分支）")

        Logger.shared.info(category, "DEF-157 secret-file-permission regression probe")

        // logQueue.sync barrier：等待异步 writeToFile 落地后再 stat（getLogFilePath 内部走 logQueue.sync）。
        _ = Logger.shared.getLogFilePath(for: category)

        try require(FileManager.default.fileExists(atPath: logPath), "T-1 写入后日志文件已创建")

        guard let attrs = try? FileManager.default.attributesOfItem(atPath: logPath),
              let perms = (attrs[.posixPermissions] as? NSNumber)?.int16Value else {
            throw SecretFilePermissionTestFailure.assertion("T-1 posixPermissions 可读（NSNumber）")
        }
        let mode = Int(perms) & 0o777
        try require(mode == 0o600,
                    "T-1 新建日志文件权限位 == 0600（实测 \(String(format: "0%o", mode))）")
    }

    // ─────────────────────────────────────────────────────────────────
    // T-2：静态源码守卫——Logger.swift 新建分支含 DEF-157 chmod 0600（防删除回归）
    // ─────────────────────────────────────────────────────────────────
    do {
        print("  ▶ T-2: Logger.swift writeToFile creation branch has DEF-157 chmod 0600 guard")
        let src = secretFilePermSourceOf("Sources/CloudDriveSupport/Logger.swift")

        // 正向：data.write 创建调用在位（新建分支仍存在）
        try require(src.contains("data.write(to: logFile"), "T-2 Logger.swift 含 data.write(to: logFile 创建调用")

        // 正向：DEF-157 显式 chmod 0600 在位（防删除回归）
        try require(src.contains("setAttributes([.posixPermissions: 0o600]"), "T-2 Logger.swift 含 setAttributes([.posixPermissions: 0o600]（DEF-157 chmod）")

        // 正向：DEF-157 标记注释在位（追溯锚点）
        try require(src.contains("DEF-157"), "T-2 Logger.swift 含 DEF-157 注释锚点")
    }

    print("  🎉 Secret File Permission Regressions: all checks passed")
}
