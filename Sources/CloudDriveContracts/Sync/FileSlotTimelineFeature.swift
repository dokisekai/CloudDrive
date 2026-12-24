import Foundation

/// Production preview admission is compiled into the fixture-only build.
/// Do not consult this policy when recovering an already accepted mutation.
public enum FileSlotTimelineFeature {
    /// Exact signed-release preview scope, independent of user-visible names
    /// and runtime environment. UUID normalization permits case only.
    private static let liveFixtureVaults: Set<String> = [
        "19C05077-4BB0-4968-9256-F7E703421AB5",
        "7A39038B-F6BE-4C47-81BC-EA69ECE0A1D6",
        "A439BC6B-E139-4297-8C32-EC39C3EF7394",
        "92C30583-A633-428D-936F-A90355EBAD88",
        "AEB5B690-59AA-4281-945A-08A1BC35674C",
        // MBP local WebDAV fixture created 2026-12-23; never a real user vault.
        "46BCB1CC-1172-4614-AA74-149A39820C01",
        // MBP loopback-only protocol matrix fixtures; exact verified domain IDs.
        "5DC750DE-08CC-4E30-9413-7E1A7FEAA6F7",
        "31FCAAE9-FE8B-40AE-9C0E-9890B7D8ECFC",
        "E322CBDB-C53B-4213-964A-2881A0080185",
        "6D18D95B-F841-4D19-8985-EA9168F67055",
        "C752982D-F7E9-4E33-80D1-CC735638925A",
        // Fresh local-only SMB and explicit FTPS synthetic Finder fixtures, 2026-12-24.
        "E8CA6A52-0F4A-4E71-BA5B-FD085367383F",
        "2648DD5B-779D-4E4E-859C-9BE09321AB2E"
    ]

    /// Test harness selection only. Released host/extension do not read a
    /// runtime enable variable. Synthetic test IDs may not be UUIDs.
    public static var isEnabled: Bool {
        #if DEBUG
        let process = ProcessInfo.processInfo
        return process.processName == "CloudDriveTestsRunner" &&
            process.environment["CLOUDDRIVE_TEST_FILE_SLOT_TIMELINE"] == "1"
        #else
        return false
        #endif
    }

    public static func isLiveFixtureVault(_ vaultId: String?) -> Bool {
        guard let vaultId, let id = UUID(uuidString: vaultId) else { return false }
        // Reject noncanonical forms, but accept upper/lower case identity.
        return id.uuidString.caseInsensitiveCompare(vaultId) == .orderedSame &&
            liveFixtureVaults.contains(id.uuidString)
    }

    public static var isLiveFixtureAdmissionCompiled: Bool {
        #if CLOUDDRIVE_LIVE_FIXTURE_ADMISSION
        return true
        #else
        return false
        #endif
    }

    /// Product admission always carries the current verified vault identity.
    /// Existing journal execution/recovery is independent of admission policy.
    public static func isEnabled(forVaultId vaultId: String?, qualifiedEncryptedStorage: Bool = false) -> Bool {
        guard let vaultId, !vaultId.isEmpty else { return false }
        if VaultTrashFeature.isProductionEnabled(forVaultId: vaultId, qualifiedEncryptedStorage: qualifiedEncryptedStorage) { return true }
        if isEnabled { return true }
        return isLiveFixtureAdmissionCompiled && isLiveFixtureVault(vaultId)
    }
}

/// Folder MOVE remains independently selectable in synthetic tests; the
/// compiled signed fixture preview grants precisely the same enumerated vaults.
public enum DirectoryMoveFeature {
    public static var isEnabled: Bool {
        #if DEBUG
        return FileSlotTimelineFeature.isEnabled &&
            ProcessInfo.processInfo.environment["CLOUDDRIVE_TEST_DIRECTORY_MOVE"] == "1"
        #else
        return false
        #endif
    }

    public static func isEnabled(forVaultId vaultId: String?, qualifiedEncryptedStorage: Bool = false) -> Bool {
        guard let vaultId, !vaultId.isEmpty else { return false }
        if VaultTrashFeature.isProductionEnabled(forVaultId: vaultId, qualifiedEncryptedStorage: qualifiedEncryptedStorage) { return true }
        if isEnabled { return true }
        return FileSlotTimelineFeature.isLiveFixtureAdmissionCompiled &&
            FileSlotTimelineFeature.isLiveFixtureVault(vaultId)
    }
}
