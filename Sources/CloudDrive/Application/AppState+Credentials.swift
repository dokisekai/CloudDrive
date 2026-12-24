import SwiftUI
import CloudDriveCore
import CloudDriveStorage
import FileProvider
import Network

extension AppState {
    // DEF-130：底层 CredentialStore.saveCredentialsToAppGroup 为 Void 出口（Security 模块 L183-187），
    // 内部 `_ = saveStoragePassword`/`_ = saveVaultPassword` 仍丢弃 Bool——出 App 层范围，此包装器无法观测。
    // 同族残留，建议后续在 Security 模块补 DEF-022 delete* 同型 Logger.error 出口。
    func saveCredentialsToAppGroup(vaultId: String, webdavPassword: String?, vaultPassword: String?) {
        CredentialStore.shared.saveCredentialsToAppGroup(vaultId: vaultId,
            storagePassword: webdavPassword, vaultPassword: vaultPassword)
    }

    // DEF-130：捕获 Bool 返回值，失败时 Logger.error（fail-open→可观测）。
    // UI 感知通道=Logger.error→Logs 窗口（LogWindowController）。覆盖所有经此包装器的裸调点。
    func saveWebDAVPassword(_ password: String, for vaultId: String) {
        if !CredentialStore.shared.saveStoragePassword(password, for: vaultId) {
            Logger.shared.error(.database, "AppState.saveWebDAVPassword: persist failed (vaultId=\(vaultId.prefix(8))…)")
        }
    }

    // DEF-130：捕获 Bool 返回值，失败时 Logger.error（fail-open→可观测）。
    // UI 感知通道=Logger.error→Logs 窗口（LogWindowController）。覆盖所有经此包装器的裸调点。
    func saveVaultPassword(_ password: String, for vaultId: String) {
        if !CredentialStore.shared.saveVaultPassword(password, for: vaultId) {
            Logger.shared.error(.database, "AppState.saveVaultPassword: persist failed (vaultId=\(vaultId.prefix(8))…)")
        }
    }

    func getVaultPassword(for vaultId: String) -> String? {
        return CredentialStore.shared.getVaultPassword(for: vaultId)
    }

    func getWebDAVPassword(for vaultId: String) -> String? {
        return CredentialStore.shared.getStoragePassword(for: vaultId)
    }

    func deleteWebDAVPassword(for vaultId: String) {
        CredentialStore.shared.deleteStoragePassword(for: vaultId)
    }

    func deleteVaultPassword(for vaultId: String) {
        CredentialStore.shared.deleteVaultPassword(for: vaultId)
    }

    func getBaiduTokenPayloadString(for vaultId: String) -> String? {
        let tokenStore = BaiduPanTokenStore()
        var record = (try? tokenStore.readRecordPublic(vaultId)) ?? (try? tokenStore.readRecordPublic("default")) ?? BaiduPanTokenStore.getInMemoryToken(vaultID: vaultId) ?? BaiduPanTokenStore.getInMemoryToken(vaultID: "default")
        if record == nil || record?.accessToken.isEmpty == true {
            if let kcData = CredentialStore.shared.getBaiduPanToken(for: vaultId) ?? CredentialStore.shared.getBaiduPanToken(for: "default"),
               let kcPayload = try? JSONDecoder().decode(BaiduPanTokenStore.TokenPayload.self, from: kcData),
               !kcPayload.accessToken.isEmpty {
                record = BaiduPanTokenStore.Record(
                    vaultID: vaultId,
                    accessToken: kcPayload.accessToken,
                    refreshToken: kcPayload.refreshToken,
                    expiresAt: kcPayload.expiresAt,
                    generation: kcPayload.generation,
                    needsReauth: false
                )
            }
        }
        guard let validRecord = record, !validRecord.accessToken.isEmpty else {
            return nil
        }
        let vault = vaults.first(where: { $0.id == vaultId })
        let panConfig = (vault?.storageConfig.flatMap { cfg -> BaiduPanStorageConfig? in
            if case .baidupan(let c) = cfg { return c }
            return nil
        }) ?? BaiduPanStorageConfig()
        let payload = BaiduPanTokenStore.TokenPayload(
            vaultID: vaultId,
            appID: panConfig.appID,
            clientID: panConfig.appKey,
            accessToken: validRecord.accessToken,
            refreshToken: validRecord.refreshToken,
            expiresAt: validRecord.expiresAt,
            generation: validRecord.generation,
            needsReauth: false
        )
        guard let data = try? JSONEncoder().encode(payload) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
