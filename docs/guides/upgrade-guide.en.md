# CloudDrive Installation and Upgrade

## 1. First installation
- macOS 15.1+, Apple Silicon or Intel (Universal 2).
- Extract the entire release ZIP. Keep all bundled scripts and documents together. Open Terminal in the extracted folder:
  ```bash
  bash activate.sh
  ```
- This package is pre-built with Apple Development signing; Xcode and re-signing are not required. For a non-notarized build, macOS decides normal launch authorization. If macOS presents a normal approval option, approve it yourself and retry. Stop if it reports malware, revocation, invalid signature or unavailable trust. Never remove quarantine, re-sign, or disable security protections.
- Activation copies only a first install or activates an identical installed app. It refuses a different installed build; do not drag the new app over an existing one.

## 2. Future updates
1. Back up the cloud vault and any local-only content. Wait until all transfers, moves, and deletions settle.
2. Close CloudDrive Finder windows and complete all file operations on all disks. Extract the new ZIP.
3. Run `bash activate.sh --upgrade`, read the prompt, and enter UPGRADE. The script checks signing identity, increasing version, OS/architecture, databases, credentials container, pending work and File Provider domains. It refuses uncertain or unsettled state. Development-signed builds require a normal read-only macOS launch proof. To skip the optional Finder menu refresh, use `bash activate.sh --upgrade --no-finder-refresh`.
4. Open the app and existing mount; verify library content, download/keep-downloaded state and sync. Keep the previous application backup until verified. Team, bundle IDs, extension IDs, App Group and compatible schema must remain consistent.
5. Failed checks before release can restore the previous app only when safety is proved. Once maintenance is released, do not automatically roll back databases or delete markers or backups.
6. Only when an earlier upgrade owner is known to be gone and installed trust and data health can be verified, run `bash activate.sh --upgrade --recover` and enter RECOVER. Contact the maintainer on uncertainty.

## 3. Original v0.1.1
The original unsigned Intel package is not a supported in-place upgrade. See **v0.1.1-Migration.md**. Preserve complete backups, import eligible configurations, reauthorize, and verify the remote contents. Old native domains, pins, downloaded state, passwords, tokens, and unsynced data are not guaranteed to transfer.

## 4. Risks
- Non-notarized Apple Development software may fail OS trust requirements, including after expiry or revocation. Developer ID notarization is recommended for general distribution.
- One writing device at a time is recommended. Avoid writes to a moving source tree and repeated same-name copy/delete before previous actions settle.
- Backend capabilities differ; a network or authorization failure must not be interpreted as completed cloud deletion or synchronization. Keep local-only data and contact the maintainer.
- Do not forcibly remove system domains, cache, Keychain items, previous app backups, or databases.
