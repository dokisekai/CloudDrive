import Foundation
import CloudDriveCore
import CloudDriveStorage

extension AppState {
    func testWebDAVConnection(url: String, username: String, password: String) async throws -> Bool {
        try await StorageConnectionQueries.testWebDAVConnection(url: url, username: username, password: password)
    }

    func testStorageConnection(configuration: StorageConfiguration) async throws -> Bool {
        try await StorageConnectionQueries.testStorageConnection(configuration: configuration)
    }

    func checkWebDAVVault(url: String, username: String, password: String, remotePath: String) async throws -> (connected: Bool, vaultFound: Bool, message: String) {
        try await StorageConnectionQueries.checkWebDAVVault(url: url, username: username, password: password, remotePath: remotePath)
    }

    func browseWebDAVDirectory(url: String, username: String, password: String, path: String) async throws -> (currentIsVault: Bool, folders: [RemoteFolderItem]) {
        try await StorageConnectionQueries.browseWebDAVDirectory(url: url, username: username, password: password, path: path)
    }

    func browseBaiduPanDirectory(config: BaiduPanStorageConfig, path: String) async throws -> (currentIsVault: Bool, folders: [RemoteFolderItem]) {
        try await StorageConnectionQueries.browseBaiduPanDirectory(config: config, path: path)
    }

    /// 按网盘连接配置浏览远端目录（载入加密库列表用）
    func browseDriveDirectory(config: StorageConfiguration, path: String) async throws -> (currentIsVault: Bool, folders: [RemoteFolderItem]) {
        guard config.isEnabled else { throw StorageError.notSupported(L("baidu_direct_disabled")) }
        return try await StorageDirectoryBrowser.browse(client: StorageClientFactory.createClient(configuration: config), path: path)
    }
}
