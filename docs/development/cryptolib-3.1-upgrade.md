# CryptoLib 3.1.0 migration and distribution gate

- Pinned official 3.1.0 commit: `70fe9a0e6de59934998a538557f8ec680a2590bb`; both SwiftPM and Xcode resolve the same exact version. Source: https://github.com/cryptomator/cryptolib-swift/tree/3.1.0.
- Upstream README states AGPLv3 for FOSS projects or a separate commercial LGPL-derived license. The upstream LICENSE.txt is AGPLv3. Upgrading does not grant a different license. CloudDrive's MIT notice is retained for the original code; do not describe the combined executable as MIT-only.
- Public distribution requires selecting an applicable license path, providing corresponding source and applicable dependency notices/obligations. No relicensing of CloudDrive or public distribution is authorized by this engineering migration.
- Base32 is no longer a separate SwiftPM dependency. Native libsmb2 7.0.0 and libnfs 8.1.0 retain their pinned source and LGPL notices.
- URL content operations are async throws, including cancellation. The upstream checked read/write loops replace the old 1.1.0 EOF patch. No vault format or on-disk identifier change is intended. Verification status must be based on actual tests, not the version number.
- Xcode uses the same development signing identity across the parent and extensions and embeds the pinned native bridges. On a fresh checkout prepare the native inputs once using the existing build scripts:
  `scripts/build-direct-nfs-bridge.sh` and `scripts/build-direct-smb-bridge.sh`. Packaging prepares universal inputs before building.
- Validate legacy format 7/8 fixtures, file names/long names, password change, empty and multi-chunk data, failure/cancellation cleanup, range access, real backend writes and installed Finder operations independently. Do not enable production features in a debug build or operate on business vaults for testing.


## 2026-12-24 latest upstream validation

Baseline: internal integration branch `a9547764` plus the migration changes. The current local Release build is arm64, using Xcode 27.3; main app, File Provider, quick action and native libraries pass strict signature verification. No new package, installed application or real Finder operation is claimed.

- Targeted regression entry: 15/15 suites passed, including 18/18 secure-temp assertions and corrupt/cancelled output preservation.
- Independently linked 1.1.0 -> 3.1.0 and 3.1.0 -> 1.1.0 in both Format 7 and Format 8: masterkey, stable directory digest, three encrypted names and seven payload lengths per direction (28 verified cross-version payloads). No user vault was used.
- The earlier 184/184 full default run predates the latest upstream changes. As requested, the newer full regression was interrupted and is not a pass. Six-protocol live and installed Finder release acceptance remain separate.
- The packaging step has been updated to include the upstream AGPLv3 license and exact-source reference; packaging/publication has not been execution-tested or authorized. Do not infer MIT-only distribution rights.
