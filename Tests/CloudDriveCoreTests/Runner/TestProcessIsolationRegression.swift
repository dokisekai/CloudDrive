import Foundation
import CloudDriveCore

private enum TestProcessIsolationFailure: Error {
    case assertion(String)
}

/// 所有 runner 入口执行前调用：测试日志/Vault DB/缓存必须落在隔离根，
/// 不得触碰真实 App Group；直接 swift run（无 test.sh 环境变量）也须隔离。
func runTestProcessIsolationRegressionTests() throws {
    func require(_ condition: Bool, _ message: String) throws {
        if !condition { throw TestProcessIsolationFailure.assertion(message) }
    }

    try require(ProcessInfo.processInfo.processName == "CloudDriveTestsRunner",
                "T-1: 隔离回归只能由 CloudDriveTestsRunner 执行")

    let shared = CloudDrivePaths.sharedDirectory.standardizedFileURL
    try require(!shared.path.contains("/Library/Group Containers/5M96Q46T25.group.net.aabg.CloudDrive/"),
                "T-2: 测试 sharedDirectory 不得指向生产 App Group，实际=\(shared.path)")

    if let configured = ProcessInfo.processInfo.environment["CLOUDDRIVE_TEST_SHARED_DIRECTORY"] {
        let expected = URL(fileURLWithPath: configured, isDirectory: true).standardizedFileURL
        try require(shared.path == expected.path,
                    "T-3: test.sh 显式隔离根必须被精确采用，expected=\(expected.path) actual=\(shared.path)")
    }

    let vaultId = "test-process-isolation-\(UUID().uuidString)"
    let vault = CloudDrivePaths.vaultDirectory(for: vaultId).standardizedFileURL
    defer { try? FileManager.default.removeItem(at: vault) }
    try require(vault.path.hasPrefix(shared.path + "/Vaults/"),
                "T-4: 测试 Vault 目录必须派生自隔离 sharedDirectory，vault=\(vault.path)")

    print("✅ [TestProcessIsolation] All T-1~T-4 checks passed (root=\(shared.path))")
}
