import Foundation
import CloudDriveContracts
import CloudDriveStorage

/// 仅在显式指定 --baidu-auth-live 时运行。独立授权，不访问已有账号或修改网盘内容。
func runBaiduAuthServiceLive() async throws {
    enum Failure: Error { case wrongService, authorization, quota, rotation }
    let config = BaiduPanStorageConfig()
    guard BaiduPanStorageConfig.validatedAuthServiceBaseURL(config.authServiceURL) != nil else { throw Failure.wrongService }
    let id = "auth-test-" + UUID().uuidString
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(id)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = BaiduPanTokenStore(dbURL: dir.appendingPathComponent("tokens.db"))
    defer { store.delete(vaultID: id) }
    let client = BaiduPanAPIClient(config: config, vaultID: id, session: URLSession(configuration: .ephemeral), tokenStore: store)
    let device = try await client.requestDeviceCode()
    print("LIVE https://openapi.baidu.com/device \(device.user_code)")
    fflush(stdout)
    let deadline = Date().addingTimeInterval(TimeInterval(device.expires_in))
    var delay = max(5, device.interval)
    while Date() < deadline {
        try await Task.sleep(nanoseconds: UInt64(delay) * 1_000_000_000)
        let result = try await client.exchangeDeviceCode(device.device_code)
        if result.error == "authorization_pending" { continue }
        if result.error == "slow_down" { delay += 5; continue }
        guard result.error == nil else { throw Failure.authorization }
        try client.persistAuthorized(result)
        for round in 0...2 {
            // 只改变本地过期状态，让普通容量查询通过生产代码自动刷新。
            if round > 0 { store.forceInvalidateToken(vaultID: id) }
            let quota = try await client.quota()
            guard quota.errno == 0, quota.total != nil else { throw Failure.quota }
            BaiduPanTokenStore.clearInMemoryTokens()
            guard let saved = try store.readRecordPublic(id),
                  saved.generation == round, saved.expiresAt > Date(), !saved.needsReauth
            else { throw Failure.rotation }
            print("LIVE quota OK generation=\(round)")
        }
        return
    }
    throw Failure.authorization
}
