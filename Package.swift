// swift-tools-version: 5.9
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription
import Foundation

// Explicit build-time opt-in for the signed live-fixture preview. The
// manifest grants only a compile definition; runtime policy contains the
// immutable five-ID allowlist and never reads this build environment.
let liveFixtureAdmissionSettings: [SwiftSetting] =
    ProcessInfo.processInfo.environment["CLOUDDRIVE_BUILD_LIVE_FIXTURE_ADMISSION"] == "1"
    ? [.define("CLOUDDRIVE_LIVE_FIXTURE_ADMISSION", .when(configuration: .release))]
    : []

// Qualified production workflows are the default in ordinary Release builds.
// Fixture preview is mutually exclusive. Explicit 0 remains a build-time
// qualification escape hatch; never use it to downgrade an activated vault.
let requestedProductionAdmission = ProcessInfo.processInfo.environment["CLOUDDRIVE_BUILD_PRODUCTION_VAULT_TRASH"]
let productionVaultTrashSettings: [SwiftSetting] =
    liveFixtureAdmissionSettings.isEmpty && (requestedProductionAdmission == nil || requestedProductionAdmission == "1")
    ? [.define("CLOUDDRIVE_PRODUCTION_VAULT_TRASH", .when(configuration: .release))]
    : []

let package = Package(
    name: "CloudDrive",
    defaultLocalization: "en",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        // Libraries
        .library(name: "CloudDriveCore", targets: ["CloudDriveCore"]),
        .library(name: "CloudDriveStorage", targets: ["CloudDriveStorage"]),
        .library(name: "CloudDriveFileProvider", targets: ["CloudDriveFileProvider"]),
        
        // Executables
        .executable(name: "CloudDriveApp", targets: ["CloudDriveApp"]),
        .executable(name: "CloudDriveTestsRunner", targets: ["CloudDriveTestsRunner"])
    ],
    dependencies: [
        .package(url: "https://github.com/cryptomator/cryptolib-swift.git", exact: "3.1.0"),
        .package(url: "https://github.com/dropbox/SwiftyDropbox.git", exact: "10.2.4"),
        .package(url: "https://github.com/google/google-api-objectivec-client-for-rest.git", exact: "5.5.1"),
        .package(url: "https://github.com/AzureAD/microsoft-authentication-library-for-objc.git", exact: "2.19.2")
    ],
    targets: [
        // Layer 0: Contracts & Support
        .target(
            name: "CloudDriveContracts",
            dependencies: [],
            swiftSettings: liveFixtureAdmissionSettings + productionVaultTrashSettings
        ),
        .target(
            name: "CloudDriveSupport",
            dependencies: [],
            resources: [.process("Localization")],
            linkerSettings: [
                .linkedFramework("IOKit")
            ]
        ),
        
        // Layer 1: Persistence, Security, Crypto & Vault Format
        .target(
            name: "CloudDrivePersistence",
            dependencies: [
                "CloudDriveContracts",
                "CloudDriveSupport"
            ],
            linkerSettings: [
                .linkedLibrary("sqlite3")
            ]
        ),
        .target(
            name: "CloudDriveSecurity",
            dependencies: [
                "CloudDriveContracts",
                "CloudDriveSupport",
                "CloudDrivePersistence",
                .product(name: "CryptomatorCryptoLib", package: "cryptolib-swift")
            ],
            linkerSettings: [
                .linkedLibrary("sqlite3")
            ]
        ),
        .target(
            name: "CloudDriveCrypto",
            dependencies: [
                "CloudDriveContracts",
                "CloudDriveSupport",
                .product(name: "CryptomatorCryptoLib", package: "cryptolib-swift")
            ]
        ),
        .target(
            name: "CloudDriveVaultFormat",
            dependencies: [
                "CloudDriveContracts",
                "CloudDriveSupport",
                "CloudDriveCrypto",
                .product(name: "CryptomatorCryptoLib", package: "cryptolib-swift")
            ]
        ),
        
        // Layer 2: System, Sync Engine & Cache Management
        .target(
            name: "CloudDriveSystem",
            dependencies: [
                "CloudDriveContracts",
                "CloudDriveSupport",
                "CloudDriveSecurity",
                "CloudDriveStorage"
            ]
        ),
        .target(
            name: "CloudDriveSync",
            dependencies: [
                "CloudDriveContracts",
                "CloudDriveSupport",
                "CloudDrivePersistence",
                "CloudDriveSystem",
                "CloudDriveStorage" // DEF-139: manifest 如实反映源级直接引用（SyncService+Replay.swift import CloudDriveStorage + BaiduPanErrorMapping 符号）；分层倒置异常①现状，不加深倒置
            ]
        ),
        .target(
            name: "CloudDriveCache",
            dependencies: [
                "CloudDriveContracts",
                "CloudDriveSupport",
                "CloudDrivePersistence",
                "CloudDriveSync"
            ]
        ),
        
        // Layer 3: Preview, Recovery & VFS
        .target(
            name: "CloudDrivePreview",
            dependencies: [
                "CloudDriveContracts",
                "CloudDriveSupport"
            ]
        ),
        .target(
            name: "CloudDriveRecovery",
            dependencies: [
                "CloudDriveContracts",
                "CloudDriveSupport",
                "CloudDrivePersistence",
                "CloudDriveSystem",
                "CloudDriveCache",
                "CloudDriveSync",
                "CloudDrivePreview"
            ]
        ),
        .target(
            name: "CloudDriveVFS",
            dependencies: [
                "CloudDriveContracts",
                "CloudDriveSupport",
                "CloudDrivePersistence",
                "CloudDriveCrypto",
                "CloudDriveVaultFormat",
                "CloudDriveSync",
                "CloudDriveCache",
                "CloudDriveSystem",
                "CloudDrivePreview"
            ]
        ),

        // Layer 4: OS libcurl transport for FTP/FTPS (no shell or external runtime).
        .target(name: "CloudDriveCurl", publicHeadersPath: "include", linkerSettings: [.linkedLibrary("curl")]),
        // Layer 4: Storage Module (All backends in subdirectories, unified factory interface)
        .target(
            name: "CloudDriveStorage",
            dependencies: [
                "CloudDriveCurl",
                "CloudDriveContracts",
                "CloudDriveSupport",
                "CloudDrivePersistence",
                "CloudDriveSecurity",
                .product(name: "SwiftyDropbox", package: "SwiftyDropbox"),
                .product(name: "GoogleAPIClientForRESTCore", package: "google-api-objectivec-client-for-rest"),
                .product(name: "GoogleAPIClientForREST_Drive", package: "google-api-objectivec-client-for-rest")
            ]
        ),

        // Layer 5: Core Domain & Vault Lifecycle Facade
        .target(
            name: "CloudDriveCore",
            dependencies: [
                "CloudDriveContracts",
                "CloudDriveSupport",
                "CloudDrivePersistence",
                "CloudDriveSecurity",
                "CloudDriveCrypto",
                "CloudDriveVaultFormat",
                "CloudDriveSystem",
                "CloudDriveSync",
                "CloudDriveCache",
                "CloudDriveVFS",
                "CloudDriveRecovery",
                "CloudDrivePreview",
                "CloudDriveStorage",
                .product(name: "CryptomatorCryptoLib", package: "cryptolib-swift")
            ],
            exclude: ["CloudDriveCore.h"]
        ),
        
        // System Extension & Apps
        .target(
            name: "CloudDriveFileProvider",
            dependencies: [
                "CloudDriveCore",
                "CloudDriveSecurity",
                "CloudDriveStorage"
            ],
            exclude: [
                "Info.plist",
                "CloudDriveFileProvider.entitlements",
                "en.lproj", "zh-Hans.lproj", "af.lproj", "zu.lproj", "yo.lproj", "ha.lproj", "am.lproj", "ml.lproj", "si.lproj", "kn.lproj", "pa.lproj", "gu.lproj", "cy.lproj", "ga.lproj", "lo.lproj", "gl.lproj", "eu.lproj", "bs.lproj", "mk.lproj", "sq.lproj", "az.lproj", "hy.lproj", "sw.lproj", "ne.lproj", "km.lproj", "my.lproj", "mr.lproj", "te.lproj", "ta.lproj", "mn.lproj", "ka.lproj", "kk.lproj", "uz.lproj", "be.lproj", "ca.lproj", "et.lproj", "lv.lproj", "lt.lproj", "sl.lproj", "sr.lproj", "hr.lproj", "el.lproj", "bg.lproj", "ro.lproj", "hu.lproj", "sk.lproj", "cs.lproj", "is.lproj", "sv.lproj", "nb.lproj", "fi.lproj", "da.lproj", "he.lproj", "ur.lproj", "bn.lproj", "fa.lproj", "uk.lproj", "pl.lproj", "nl.lproj", "tr.lproj", "fil.lproj", "th.lproj", "vi.lproj", "ms.lproj", "id.lproj", "hi.lproj", "ar.lproj", "ru.lproj", "pt-BR.lproj", "pt-PT.lproj", "es-419.lproj", "es-ES.lproj", "it.lproj", "fr.lproj", "de.lproj", "ko.lproj", "ja.lproj", "zh-HK.lproj", "zh-TW.lproj", "en-GB.lproj", "en-US.lproj", "zh-CN.lproj"
            ]
        ),
        .executableTarget(
            name: "CloudDriveApp",
            dependencies: [
                "CloudDriveCore",
                "CloudDriveStorage",
                "CloudDriveSystem",
                .product(name: "MSAL", package: "microsoft-authentication-library-for-objc")
            ],
            path: "Sources/CloudDrive",
            exclude: [
                "Info.plist",
                "CloudDrive.entitlements",
                "Assets.xcassets",
                "en.lproj", "zh-Hans.lproj", "af.lproj", "zu.lproj", "yo.lproj", "ha.lproj", "am.lproj", "ml.lproj", "si.lproj", "kn.lproj", "pa.lproj", "gu.lproj", "cy.lproj", "ga.lproj", "lo.lproj", "gl.lproj", "eu.lproj", "bs.lproj", "mk.lproj", "sq.lproj", "az.lproj", "hy.lproj", "sw.lproj", "ne.lproj", "km.lproj", "my.lproj", "mr.lproj", "te.lproj", "ta.lproj", "mn.lproj", "ka.lproj", "kk.lproj", "uz.lproj", "be.lproj", "ca.lproj", "et.lproj", "lv.lproj", "lt.lproj", "sl.lproj", "sr.lproj", "hr.lproj", "el.lproj", "bg.lproj", "ro.lproj", "hu.lproj", "sk.lproj", "cs.lproj", "is.lproj", "sv.lproj", "nb.lproj", "fi.lproj", "da.lproj", "he.lproj", "ur.lproj", "bn.lproj", "fa.lproj", "uk.lproj", "pl.lproj", "nl.lproj", "tr.lproj", "fil.lproj", "th.lproj", "vi.lproj", "ms.lproj", "id.lproj", "hi.lproj", "ar.lproj", "ru.lproj", "pt-BR.lproj", "pt-PT.lproj", "es-419.lproj", "es-ES.lproj", "it.lproj", "fr.lproj", "de.lproj", "ko.lproj", "ja.lproj", "zh-HK.lproj", "zh-TW.lproj", "en-GB.lproj", "en-US.lproj", "zh-CN.lproj"
            ]
        ),
        .executableTarget(
            name: "CloudDriveTestsRunner",
            dependencies: [
                "CloudDriveFileProvider",
                "CloudDriveCore",
                "CloudDriveStorage",
                "CloudDriveSystem",
                .product(name: "CryptomatorCryptoLib", package: "cryptolib-swift")
                // DEF-124: CloudDriveApp 不列入 runner deps——SwiftUIMacros 环境问题
                // （learnings #34，CLT 缺插件 clean HEAD 可复现）会致 `swift run` 在 CLT 永红。
                // runner 现有依赖（Core+Storage+System）已覆盖 CloudDriveApp 非 UI 可编译子集；
                // app 层全量编译由 test.sh `swift build --target CloudDriveApp` 步骤以
                // graceful degradation 承担（Xcode 环境编译 / CLT 命中 SwiftUIMacros 降级跳过）。
            ],
            path: "Tests/CloudDriveCoreTests"
        )
    ]
)
