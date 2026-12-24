# Finder revision, cache and incident verification (1.2)

## Confirmed incident
On 2026-12-22, 15:33–15:54 CST, the installed release produced 12 rejected Finder modify operations (NSFileProviderError -2009). All 12 logged versions were short, complete ETag tokens with identical opaque bytes: old unquoted, current quoted. No user file contents, names or revision values are included in this record.

## Shared contract
- ContentRevision canonicalizes only valid strong opaque identifiers; preserves case and rejects absent, malformed and weak validators for cache/read proof.
- Finder accepts the legacy bare or quoted version *only when the same content identity is demonstrated*. Historical hashed long tokens are matched against actual observed revisions.
- Full and partial hydration share the same strong comparison and use the separately observed remote baseline rather than the local baseline as cache freshness evidence. A genuine mismatch remains a version error; conditional remote mutation safeguards are unchanged.
- Direct and encrypted VFS listing state uses the shared proof. A file with bytes but no reliable remote proof is not reported as the most recent remote version. No old data or cache is deleted.
- WebDAV pinned and fallback reads no longer strip weak validators and accept them as byte proof. HTTP wire conditions remain strict.
- Failed full/partial Finder reads are shown separately as historical incidents in the failure tab, scoped per vault, not as active retryable tasks. Cancellation is recorded as SKIP; partial successes stay out of completed transfers. Diagnostic text avoids raw revision values.

## Release gate
1. Focused regression: old/new quote form, weak/malformed/missing tag, real different revision, case difference, legacy long token and cloud cache state.
2. Test every adapter (WebDAV, S3, SMB, FTP, FTPS, NFS) using an actual returned revision, old version form, pinned byte read and cache presentation, in addition to each protocol's normal capability/conflict suite.
3. Run full reliability and release security tests; compile signed ARM64/x86_64 app and extension.
4. Before actual upgrade, back up encrypted credential/registry databases and old app; no active real transfers. Validate installed extension, mounted vault and Finder operations without clearing the cache or changing user data.

A protocol suite proves synthetic, controlled operations, not every live NAS or every Finder callback; real network failures and true remote conflicts can still occur. The shared contract prevents the confirmed formatting-only failure across all adapters.

## Verified release result (2026-12-22)
- Focused Finder state, full reliability regression, and release hardening (including cross-origin S3 redirect deny) completed successfully.
- Signed sandbox protocol suite: 303 passed, 0 failed, including all six actual adapter legacy revision/pinned-read probes; WebDAV live-server capability regression: 31 passed, 0 failed.
- Signed Universal 2 (main app, Finder extension, four native libraries), ZIP integrity and deep strict signature verified. Version 1.2 build 3.
- SHA-256 of release ZIP: 7a4d7c2d52f05067ea6a90d9d4aa243c38d5bed2460eedc46d442e6c0b2832d7.
- Production upgrade: three encrypted SQLite databases passed integrity-checked online snapshot before migration. Old app archive integrity verified. Active transfers were zero; old app normally exited before swapping signed bundle. Old app and backups retained.
- Installed 1.2 File Provider registered and existing WebDAV vault mounted successfully. Real Finder: known non-sensitive prior test file initially not downloaded; opened, downloaded, then opened again directly in TextEdit from CloudStorage, with no warning icon. Post-install focused system log query did not find a matching new version rejection.
- App Language changed from System to English and back to System, preference UI updated immediately.
- This is a demonstrated successful real-file repeat-open, not blanket proof of all live server implementations. Further risk design: finder-sync-state-root-cause-design.md. No remote Git push or production data deletion.
