import Foundation
import CloudDriveCore
import CloudDriveStorage

func runStorageAvailabilityRegressionTests() async throws {
    guard StorageType.webdav.isAvailable, !StorageType.baidupan.isAvailable else {
        throw StorageError.invalidOperation
    }
    let disabled: [StorageConfiguration] = [
        .local(LocalStorageConfig(path: "/tmp")),
        .s3(S3StorageConfig(bucket: "disabled", accessKey: "", secretKey: "")),
        .ftp(FTPStorageConfig(host: "127.0.0.1", username: "", password: "")),
        .smb(SMBStorageConfig(host: "127.0.0.1", share: "disabled")),
        .nfs(NFSStorageConfig(host: "127.0.0.1", export: "/disabled", uid: 1, gid: 1)),
        .pan123(Pan123StorageConfig()),
        .baidupan(BaiduPanStorageConfig(appID: "disabled-test", appKey: "", clientSecret: ""))
    ]
    for configuration in disabled {
        guard !configuration.isEnabled else { throw StorageError.invalidOperation }
        let client = StorageClientFactory.createClient(configuration: configuration)
        guard !(client is BaiduPanStorageClient) else { throw StorageError.invalidOperation }
        do { _ = try await StorageClientFactory.testConnection(configuration: configuration); throw StorageError.invalidOperation } catch StorageError.notSupported { }
        do {
            _ = try await client.listDirectory(path: "/")
            throw StorageError.invalidOperation
        } catch StorageError.notSupported { }
    }
    let legacy = VaultInfo(id: "disabled", name: "legacy", storagePath: "/tmp", createdAt: Date(), storageType: .local)
    guard !legacy.isStorageEnabled else { throw StorageError.invalidOperation }
    let legacyBridge = VaultInfo(id: "bridge", name: "legacy", storagePath: "/tmp", createdAt: Date(), storageType: .local, webdavURL: "http://127.0.0.1:28282/", webdavUsername: "local")
    do {
        _ = try await StorageClientFactory.createClient(for: legacyBridge).listDirectory(path: "/")
        throw StorageError.invalidOperation
    } catch StorageError.notSupported { }
    print("✅ Historical unqualified storage configurations remain disabled")
}
