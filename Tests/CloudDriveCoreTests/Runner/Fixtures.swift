import Foundation
import CryptoKit
import CryptomatorCryptoLib
import CloudDriveCore
import CloudDriveStorage

func runFixtureIfRequested(_ args: [String]) async throws {
    if args == ["--standard-protocol-probe"] {
        try await runStandardProtocolProbe()
        exit(0)
    }
    if args.count == 2 && args[0] == "--legacy-slot-cold-resume" {
        try await runLegacySlotColdResumeFixture(manifestURL: URL(fileURLWithPath: args[1]))
        exit(0)
    }
    if args == ["--baidu-auth-live"] {
        try await runBaiduAuthServiceLive()
        exit(0)
    }
    if args == ["--baidu-enc-live"] {
        try await runBaiduPanEncryptedLiveSmoke()
        exit(0)
    }
    if args == ["--baidu-ops-live"] {
        try await runBaiduPanOperationsLive()
        exit(0)
    }
    if args == ["--baidu-crypto-live"] {
        try await runBaiduPanCryptoGuaranteeLive()
        exit(0)
    }
    if args == ["--finder-download-fixture"] {
        // Standalone generator: local synthetic Cryptomator vault only.
        // The production app loads it independently via loopback WebDAV.
        guard let raw = ProcessInfo.processInfo.environment["CD_FINDER_DOWNLOAD_FIXTURE"],
              raw.hasPrefix("/private/tmp/clouddrive-finder-range."),
              let expected = ProcessInfo.processInfo.environment["CLOUDDRIVE_TEST_SHARED_DIRECTORY"],
              expected.hasPrefix(raw + "/") else {
            throw NSError(domain: "IsolatedFinderFixture", code: 1)
        }
        let root = URL(fileURLWithPath: raw, isDirectory: true).standardizedFileURL
        let dav = root.appendingPathComponent("dav", isDirectory: true)
        let vfs = VirtualFileSystem()
        let local = LocalStorageClient()
        vfs.configureStorage(client: local)
        _ = try await vfs.initializeVault(name: "CD-QA-Range", password: "Fixture-Range-Only-2026!", storagePath: dav.path)
        for name in ["range-read-32MiB.bin", "progress-32MiB.bin"] {
            let source = dav.appendingPathComponent(name)
            let item = try await vfs.uploadFile(localURL: source, name: name, parentId: "ROOT")
            guard let remote = item.remotePath, try await local.exists(path: remote) else {
                throw NSError(domain: "IsolatedFinderFixture", code: 2)
            }
        }
        print("✅ Isolated Finder vault populated with two independently encrypted test files")
        exit(0)
    }
}
