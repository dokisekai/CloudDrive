# Changelog / 版本变更记录

## v0.2.0 — build 50 (internal app 1.3.1), 2026-12-25

Release candidate / 发布候选，详细范围见 [双语发布说明](docs/releases/v0.2.0.md)。

### Added / 新增
- Cryptomator Format 7/8 and native Finder integration / 原生按需读取、保留下载、废纸篓与恢复等。
- Standard WebDAV, S3, SMB2/3, FTP, explicit FTPS, NFSv3 backends; direct mounts / 六协议及非加密直连。
- OAuth registration/driver integration for eligible Google Drive and Dropbox accounts; unverified OneDrive hidden.
- Durable operation queues, independent remote verification, grouped transfer/activity presentation, shared concurrency and localization.
- Universal signed distribution, activation, verified upgrade, legacy configuration migration, and owner-checked recovery scripts.

### Improved / 修复与完善
- Preserve exact object identity and confirmed bytes during copy, move, rename, modify and deletion; fail closed on uncertain remote outcomes.
- Recover from interruption without treating network failure as success or absence.
- Safely retire redundant Finder staging after durable create acceptance; preserve excluded files, interrupted writes, and external sources.
- Align localized recovery warning assertion with both languages.
- Refine main overview, settings, menu bar, logs and provider selection; minimize production diagnostic exposure.

### Verification / 验收
See [build 50 validation](docs/testing/v0.2.0-build50-validation.md). Checks are scope-specific and do not establish every live configuration or multi-device conflict combination.

### Compatibility / 升级风险
Original unsigned Intel v0.1.1 cannot be overwritten in place. Configuration-only migration needs backups, reauthorization and cloud content checks. Same-identity later upgrades use `bash activate.sh --upgrade`. Non-notarized development signature and backend qualifications remain limitations.

## v0.1.1 — historical preview / 历史预览

Early WebDAV/Cryptomator Finder preview. Retained for historical reference; use a verified later version for new testing. Original unsigned Intel binary is not a supported in-place update source.
