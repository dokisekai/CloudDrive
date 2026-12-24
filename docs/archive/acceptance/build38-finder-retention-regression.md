# Build 38: Finder namespace retention on unavailable storage

## Incident and rule

A legacy `demo` mount still used the intentionally disabled Baidu direct backend. The File Provider returned `noSuchItem` (-1005) when its storage refused a request (`StorageError.notSupported`). Finder interpreted the error as an absent logical item and could remove the local presentation when the user selected or opened it, even though the error did not prove a deletion. No Baidu direct access was re-enabled.

Only explicit logical identity absence/retirement, verified remote reconciliation, or an accepted and verified delete may remove a Finder item. A transport/protocol/authentication failure, unavailable vault, ambiguous raw 404 (which may refer to an encrypted auxiliary file), invalid path, missing local metadata, missing remote path, or disappearing extension is not evidence of a logical deletion. Preserve the item and report a synchronization/availability error. A failed remote listing with an unknown empty cache must return an error rather than publish an empty directory; preserve the existing valid-cache fallback. Genuine remote-first deletion and stable identity retirements remain unchanged.

## Acceptance on MBP, 2026-12-24 (UTC+8)

- Full default regression: 183/183 suites passed.
- File Provider group and transaction-focused checks: 16/16 executed suites passed; one timeline-only suite rejected the test invocation without its required isolated feature flag. The corrected invocation with `CLOUDDRIVE_TEST_FILE_SLOT_TIMELINE=1` passed 5/5 (including the directory snapshot and both File Provider regressions). Added runtime assertions cover disabled storage, transport, permissions, raw missing auxiliary objects, missing vault and metadata, explicit logical absence, and an enumeration observer rejecting an unavailable empty listing.
- Build 38: app and extension dual-architecture (`arm64`, `x86_64`), development signature verified, installed with the project install script. No vault database reset, migration or cleanup. Build 37 app archived for rollback.
- Real Finder, legacy demo: 9 visible entries (11 including hidden entries) before and after. Single-click existing file, single-click folder, and double-click existing test file all retained the entries. Actual callbacks returned -1004 (server unavailable), not -1005. The disabled backend remains inaccessible. This does not establish remote presence for previously missing entries and must not be used to claim they were restored.
- Real mounted isolated WebDAV: a downloaded file (104 allocated blocks) and its directory remained during a deliberately paused loopback-only server; after server restoration, inode, size, file SHA-256 and directory children were unchanged. This is an offline cached-content/namespace check, not a claim of fresh cloud-only download while offline.
- Real mounted isolated S3: six object combinations, all six stages (add, modify, copy, rename, move, delete) passed with exact physical ciphertext and identity/hash proof, using `run-finder-operation-matrix.py`. This is the installed File Provider filesystem path, not a separate full native GUI rerun of all 216 build 37 cells.
- Permission and ambiguous missing-auxiliary responses are covered by runtime regression; they were not separately injected on each real remote protocol in this targeted hotfix.

## Re-run

```sh
./scripts/test.sh
CLOUDDRIVE_TEST_FILE_SLOT_TIMELINE=1 ./scripts/test.sh --suite SettledDirectorySnapshot,ManagedLongMoveJournal,ManagedDirectoryCreateJournal,FileProviderPresentation,ItemAliasStore
```

Use the existing `docs/testing/finder-native-automation-runbook.md` isolated mounted workflow for full protocol acceptance. Never disconnect, clean, or reset a production mount to test this fault.
