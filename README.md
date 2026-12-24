# CloudDrive

[简体中文](README_CN.md) · [Website](https://clouddrive.aabg.net) · [Releases](https://github.com/dokisekai/CloudDrive/releases) · [Documentation](docs/README.md) · [Languages](docs/guides/languages.md)

**Native macOS File Provider for cloud storage and Cryptomator vaults.** Browse and manage encrypted or direct-mounted remote files in Finder, without a kernel extension or third-party FUSE.

## v0.2.0: From a WebDAV preview to a multi-protocol Finder cloud drive

**v0.2.0 (build 50) is recommended.** v0.1.1 was an early preview retained for historical reference. This release builds on Cryptomator integration and native on-demand Finder access, expanding storage options and improving file operations, synchronization reliability, and application updates.

### What's changed since v0.1.1

| Capability | v0.1.1 | v0.2.0 |
| --- | --- | --- |
| Storage connectivity | Focused on WebDAV | Six standard backends: WebDAV, S3-compatible, SMB2/3, FTP, explicit FTPS and NFSv3; new qualified Google Drive / Dropbox OAuth drivers |
| Mount types | Focused on encrypted Cryptomator vaults | Cryptomator Format 7/8 (new vaults use Format 8) and unencrypted direct mounts, subject to backend capabilities |
| Finder file operations | Native placeholders and basic synchronization | Improved creation, editing, upload/download, copy, move, rename, multi-selection and nested directory deletion |
| Local availability | On-demand access and remove download | Improved keep downloaded / unpin, native cloud and transfer indicators, and folder status |
| Trash and recovery | Early deletion/recovery design | Finder Trash, restore and permanent deletion; improved nested, mixed selection and in-flight transfer cases |
| Synchronization | Early transactional sync engine | Durable operation queues, ordered operations, identity checks, concurrent transfers, retry backoff and interruption recovery |
| Data protection and disk space | Early cache management | Unified vault semantics, remote verification, long-name and directory handling; redundant staging retired after verified upload |
| Application experience | Basic management and menu bar | Separate encrypted/direct mounts, storage management, transfer progress, activity, settings and 82-language resources |
| Installation and updates | Original unsigned Intel release package | Apple Development-signed Universal 2 package, activation, update preflight, failure protection and legacy configuration migration |

### What you can do today

- **Manage files in Finder:** open and download remote files on demand, copy/paste, edit, rename, move and delete files or nested folders. Use Finder's Trash and restore workflow.
- **Use Cryptomator vaults:** open existing Format 7/8 vaults created by compatible Cryptomator clients or create a new Format 8 vault. Content and names use the encrypted vault format, with unified encrypted-path and directory identity operations. Compatible, qualified WebDAV aggregation services can also be used.
- **Control local disk usage:** File Provider manages downloaded content. Download now, remove download, keep downloaded and unpin provide choices for on-demand access or offline availability. macOS and the extension determine actual menus, cloud icons and progress indicators.
- **Mount ordinary cloud directories:** eligible backends can mount unencrypted files directly in Finder without creating a vault. Direct mounts do not encrypt remote file contents or names.
- **Track transfers and recover interrupted work:** configurable shared upload/download concurrency limits, file and folder progress, operation and activity lists, retry and persistent operations that can resume after reconnection or restart. Actual concurrency depends on the backend and consistency requirements.
- **Update more safely:** the installer checks signing identity, extensions, database, queues and unsynchronized data, stopping when safety checks fail. Verified same-identity upgrades preserve existing Finder domains without requiring users to re-sign the app.

### Important limitations

- Non-WebDAV standard backends require qualification. Google Drive / Dropbox are subject to OAuth scope, provider limits and write qualification. OneDrive remains hidden until live validation succeeds.
- Use one writing device at a time. Cross-device concurrency, server-side atomic transactions, resumable transfers, package files and symbolic links are not universally supported.
- Wait for synchronization before editing a moving source directory or recreating and deleting same-name copies in quick succession. Permanent deletion is not guaranteed to be recoverable.
- The original v0.1.1 installation cannot be overwritten in place. Back up and follow the migration guide below; non-notarized development signatures do not guarantee installation on every Mac.

[Full release notes](docs/releases/v0.2.0.md) · [Change history](CHANGELOG.md) · [Build 50 validation](docs/testing/v0.2.0-build50-validation.md)

This is the public-source publication snapshot; developer-local OAuth registration and official signing material are intentionally excluded. See the [public source build guide](docs/guides/public-source-build.md).

## Supported storage and boundaries

| Provider | Status / conditions |
| --- | --- |
| WebDAV | Standard direct backend, encrypted and direct mounts |
| S3-compatible | Qualification required; capability depends on service |
| SMB2/3 | Direct transport, qualified cooperating single-writer namespace |
| FTP / explicit FTPS | Qualified cooperating namespace; plaintext FTP only on a trusted network or tunnel |
| NFSv3 | Qualified cooperating namespace; AUTH_SYS only on a trusted network or tunnel |
| Dropbox / Google Drive | OAuth driver integration; account authorization and write qualification apply. Not unrestricted production support. |
| OneDrive | Not shown until live driver verification succeeds |

See [storage matrix](docs/architecture/storage-matrix.md) and [driver contract](docs/architecture/storage-driver-contract.md). Direct mounts do **not** encrypt data. No cloud account, server, or concurrent-write configuration is assumed universally safe. Baidu native access is disabled; use a standard backend instead.

## Install and update

Requires macOS 15.1+ on Apple Silicon or Intel. The pre-built ZIP is Apple Development signed but not notarized; no Xcode or local re-signing is needed. macOS may require normal user launch approval. Stop on invalid/revoked or malware warnings.

Extract the complete ZIP, open Terminal in that directory:

```bash
bash activate.sh
```

For later supported updates, finish all synchronization and back up local-only files before running:

```bash
bash activate.sh --upgrade
```

**Do not drag over an existing app.** Original unsigned Intel v0.1.1 requires separate configuration migration and reauthorization; native domains, pin state and unsynced local data are not guaranteed to transfer. Follow the [installation and update guide](docs/guides/upgrade-guide.en.md), [user guide](docs/guides/usage-guide.en.md) and [troubleshooting](docs/guides/distribution-troubleshooting.en.md).

Synchronization is not a backup. Preserve local-only content and vault backups before updating.

## Developer workflow

- Open CloudDrive.xcodeproj in Xcode; use Run for ordinary iterations and targeted Finder/extension verification.
- Use isolated fixtures. Select only relevant tests for an incremental change, e.g. `bash scripts/test.sh --suite CreateAcceptance`.
- Run full release gates only for formal acceptance; `bash scripts/test-reliability-gates.sh all` lists/runs the complete automated gate plan. Live Finder gestures are a separate verification, never inferred from module tests.
- Package with explicitly increasing build number: `CLOUDDRIVE_PACKAGE_BUILD_NUMBER=<new-number> bash scripts/package.sh Release`. Do not re-sign a release on an end user's Mac.

See [development and signing](docs/development/README.md), [test index](docs/testing/README.md), and [architecture](docs/architecture/README.md).

## Project organization

| Path | Purpose |
| --- | --- |
| Sources/ | Application, File Provider, crypto, VFS, sync, persistence, drivers |
| Native/ | Native SMB/NFS bridge sources and reproducible patches |
| Config/ | OAuth/build templates; local credentials are ignored by git |
| Tests/ | Isolated regression fixtures and acceptance suites |
| scripts/ | Build, test, package, activation, upgrade and migration tools |
| docs/ | Current user, architecture, developer, testing and release documentation |
| website/ | Public static website |

## Language support

CloudDrive includes **82 localization catalogs** (80 language/region variants plus two compatibility catalogs), including English, Simplified and Traditional Chinese, Japanese, Korean, Spanish, Portuguese, German, French, Arabic, Hindi, Russian and many more.

See the [full supported-language list](docs/guides/languages.md) and choose a display language in Settings → General.

## License

The combined application is offered under [AGPLv3](LICENSE). Existing MIT notices are preserved in [LICENSE-MIT.txt](LICENSE-MIT.txt); earlier releases retain their original license. See [CryptoLib license](https://github.com/cryptomator/cryptolib-swift) and [public source build](docs/guides/public-source-build.md).
