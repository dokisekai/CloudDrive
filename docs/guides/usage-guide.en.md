# CloudDrive Usage Guide

## Installation
See the Install/Upgrade guide (Upgrade-Guide.md in the distribution). macOS 15.1+, Apple Silicon or Intel. Extract the entire ZIP, open Terminal in its folder, and run `bash activate.sh`. Use `bash activate.sh --upgrade` for later supported updates.

## Add storage and libraries
1. In Storage Management, add a provider, enter its server details and credentials, or authorize an available OAuth provider.
2. Create an encrypted vault (Format 8) or add an existing Cryptomator Format 7/8 vault. Choose the correct remote folder and preserve its password.
3. Direct mounts map an ordinary remote directory without encrypting names or content.
4. After qualification, authorization, unlocking and mounting, the library appears in Finder Locations.
5. Standard protocols include WebDAV, S3-compatible storage, SMB2/3, FTP, explicit FTPS and NFSv3. Non-WebDAV requires backend qualification. FTP/NFS should use a trusted network or secure tunnel. Google Drive/Dropbox OAuth and write qualification depend on provider permissions; unvalidated OneDrive is hidden.

## Everyday Finder use
- Drag or copy/paste files and directories, rename, move or edit. Open cloud-only files to download on demand. Wait for transfer/sync status to settle.
- Download Now downloads a file; Remove Download releases eligible local data without deleting cloud content; Keep Downloaded requests retention. Unpin first when relevant. Menu wording/icons are controlled by macOS and supported extension features.
- Move to Trash and delete through Finder. Emptying Trash is not guaranteed recoverable. Unconfirmed requests, connection errors and authorization failures are not proof of cloud deletion.
- Not every native package type or symbolic link is supported; preserve originals when an item is unsupported.

## Transfers and synchronization
Check outstanding and failed work in Transfers. Settings configure maximum shared upload/download concurrency; actual concurrency depends on backend, network and consistency constraints. During network interruptions keep local-only changes; verify retry completion after reconnection.
- One writing device at a time is recommended.
- During a directory move, do not write into the source directory before cloud sync completes.
- Wait for copy/delete to settle before repeatedly creating the same-name copy.
- Providers lacking atomic or conditional operations cannot guarantee cross-device conflict-free writes. Synchronization is not a backup substitute.

## Quit, update or troubleshoot
Use the menu bar to monitor libraries, open Finder, mount or unmount. Finish synchronization and preserve unique content before unmounting or quitting. See the Upgrade Guide and Distribution Troubleshooting. Do not manually remove system domains, caches or databases.
