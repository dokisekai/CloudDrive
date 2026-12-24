# CloudDrive Distribution Troubleshooting

| Symptom | Safe action |
| --- | --- |
| macOS refuses first launch | Extract the whole release and run its activation script. Use only a normal approval offered by macOS. Stop on malware, revocation, or invalid signatures. |
| Different build already installed | Finish synchronization and use `bash activate.sh --upgrade`. Original v0.1.1 needs the separate migration guide. |
| No Finder mount | Add, authorize and unlock the vault. Enable cloud storage in Finder's sidebar settings, then check extension selection. |
| Stale Finder menus | Finish all file operations and relaunch Finder normally; do not kill fileproviderd or remove domains. |
| Upgrade preflight refuses | Preserve the existing app, configuration, queues and cache. Resolve the reported state before retrying; do not delete data to bypass the check. |
| Network/authorization failure | Confirm server URL, credentials, and capabilities. Preserve local-only content; OAuth availability depends on the provider. |

Read-only diagnostics:
```bash
pluginkit -m -v -i net.aabg.CloudDrive.CloudDriveFileProvider
pluginkit -m -v -i net.aabg.CloudDrive.QuickAction
codesign --verify --deep --strict /Applications/CloudDrive.app
```
Integrity verification is distinct from certificate trust and normal launch authorization.

For uninstalling, finish syncing, back up local-only content, unmount and quit normally, then move the app to Trash. Do not wipe the App Group, Keychain, or system File Provider database; data cleanup requires independent evidence that no unique data remains.
