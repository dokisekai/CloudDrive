import Foundation

/// Separately compiled release qualification. Only eligible encrypted storage
/// and its actual qualified driver may admit new production workflows.
/// A UUID or runtime environment variable cannot turn them on.
public enum VaultTrashFeature {
    public static var isProductionReleaseCompiled: Bool {
        #if CLOUDDRIVE_PRODUCTION_VAULT_TRASH
        return true
        #else
        return false
        #endif
    }

    public static func isProductionEnabled(forVaultId vaultID: String?, qualifiedEncryptedStorage: Bool) -> Bool {
        guard isProductionReleaseCompiled, qualifiedEncryptedStorage, let vaultID, let id = UUID(uuidString: vaultID),
              id.uuidString.caseInsensitiveCompare(vaultID) == .orderedSame,
              id.uuidString != "00000000-0000-0000-0000-000000000000" else { return false }
        return true
    }

    public static func isEnabled(forVaultId vaultID: String?, qualifiedEncryptedStorage: Bool = false) -> Bool {
        if isProductionEnabled(forVaultId: vaultID, qualifiedEncryptedStorage: qualifiedEncryptedStorage) { return true }
        #if CLOUDDRIVE_LIVE_FIXTURE_ADMISSION
        return qualifiedEncryptedStorage && FileSlotTimelineFeature.isLiveFixtureVault(vaultID)
        #else
        return false
        #endif
    }
}
