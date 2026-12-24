import Foundation
import CloudDriveCore
import CloudDriveStorage

@MainActor
enum StorageConnectionQueries {
    static func testWebDAVConnection(url: String, username: String, password: String) async throws -> Bool {
        print("🔍 AppState: Testing WebDAV connection...")
        
        guard let webdavURL = URL(string: url) else {
            throw appPresentationError("err_invalid_webdav_url")
        }
        
        // 配置 WebDAV
        let client = WebDAVClient(baseURL: webdavURL, username: username, password: password)
        
        // 测试连接
        let success = try await client.testConnection()
        
        print(success ? "✅ AppState: WebDAV connection test succeeded" : "❌ AppState: WebDAV connection test failed")
        return success
    }

    static func testStorageConnection(configuration: StorageConfiguration) async throws -> Bool {
        print("🔍 AppState: Testing storage connection: \(configuration.summaryDescription)")
        let success = try await StorageClientFactory.testVaultConnectionWithoutArtifacts(configuration: configuration)
        print(success ? "✅ AppState: Storage connection test succeeded" : "❌ AppState: Storage connection test failed")
        return success
    }

    static func checkWebDAVVault(
        url: String,
        username: String,
        password: String,
        remotePath: String
    ) async throws -> (connected: Bool, vaultFound: Bool, message: String) {
        guard let webdavURL = URL(string: url) else {
            throw appPresentationError("err_invalid_webdav_url")
        }
        
        let client = WebDAVClient(baseURL: webdavURL, username: username, password: password)
        
        let connected = try await client.testConnection()
        guard connected else {
            return (false, false, L("err_conn_failed_webdav"))
        }
        
        var cleanPath = remotePath.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleanPath.isEmpty || cleanPath == "/" {
            cleanPath = "/"
        } else {
            if !cleanPath.hasPrefix("/") {
                cleanPath = "/" + cleanPath
            }
            while cleanPath.hasSuffix("/") && cleanPath.count > 1 {
                cleanPath = String(cleanPath.dropLast())
            }
        }
        
        let basePath = cleanPath == "/" ? "" : cleanPath
        let hasMK = (try? await client.exists(path: "\(basePath)/masterkey.cryptomator")) ?? false
        let hasSalt = (try? await client.exists(path: "\(basePath)/salt")) ?? false
        let hasConfig = (try? await client.exists(path: "\(basePath)/vault.cryptomator")) ?? false
        let hasD = (try? await client.exists(path: "\(basePath)/d")) ?? false
        
        if hasMK {
            return (true, true, L("test_conn_success_cryptomator"))
        } else if hasSalt && hasConfig {
            return (true, true, L("test_conn_success_clouddrive"))
        } else if hasD {
            return (true, true, L("test_conn_success_vault_dir"))
        } else {
            return (true, false, L("test_conn_no_config_found", cleanPath))
        }
    }

    static func browseWebDAVDirectory(
        url: String,
        username: String,
        password: String,
        path: String
    ) async throws -> (currentIsVault: Bool, folders: [RemoteFolderItem]) {
        guard let webdavURL = URL(string: url) else {
            throw appPresentationError("err_invalid_webdav_url")
        }
        
        let client = WebDAVClient(baseURL: webdavURL, username: username, password: password)
        
        return try await client.browseDirectory(path: path)
    }

    /// 浏览百度网盘目录（点选式文件夹选择器用）。
    /// 返回路径为围栏内逻辑路径；自动识别保险库目录（含 masterkey/vault.cryptomator/salt）。
    static func browseBaiduPanDirectory(
        config: BaiduPanStorageConfig,
        path: String
    ) async throws -> (currentIsVault: Bool, folders: [RemoteFolderItem]) {
        guard StorageType.baidupan.isAvailable else {
            throw StorageError.notSupported(L("baidu_direct_disabled"))
        }
        var cleanPath = path.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleanPath.isEmpty || cleanPath == "/" {
            cleanPath = "/"
        } else {
            if !cleanPath.hasPrefix("/") { cleanPath = "/" + cleanPath }
            while cleanPath.hasSuffix("/") && cleanPath.count > 1 {
                cleanPath = String(cleanPath.dropLast())
            }
        }

        let client = BaiduPanStorageClient(config: config)
        let resources = try await client.listDirectory(path: cleanPath)

        var currentIsVault = false
        var directories: [StorageResource] = []

        for res in resources {
            let name = res.displayName.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if name == "masterkey.cryptomator" || name == "vault.cryptomator" || name == "salt" {
                currentIsVault = true
            }
            if res.isDirectory, !name.isEmpty, name != "d", name != "f", !name.hasPrefix(".") {
                directories.append(res)
            }
        }

        // 对每个子文件夹探测保险库标记（限流客户端自带节流，8 路并发探测）
        var folders: [RemoteFolderItem] = []
        for offset in stride(from: 0, to: directories.count, by: 8) {
            let slice = directories[offset..<min(offset + 8, directories.count)]
            let probed = try await withThrowingTaskGroup(of: RemoteFolderItem.self) { group in
                for dir in slice {
                    group.addTask {
                        let name = dir.displayName.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                        var isVault = false
                        let probeClient = BaiduPanStorageClient(config: config)
                        if (try? await probeClient.exists(path: "\(dir.path)/masterkey.cryptomator")) == true {
                            isVault = true
                        } else if (try? await probeClient.exists(path: "\(dir.path)/vault.cryptomator")) == true {
                            isVault = true
                        }
                        return RemoteFolderItem(path: dir.path, name: name, isVault: isVault)
                    }
                }
                var items: [RemoteFolderItem] = []
                for try await item in group { items.append(item) }
                return items.sorted { $0.name.localizedCompare($1.name) == .orderedAscending }
            }
            folders.append(contentsOf: probed)
        }

        return (currentIsVault, folders)
    }
}
