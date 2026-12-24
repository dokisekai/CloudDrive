# Reliability regression coverage and execution gates

> **Current consolidated inventory (2026-12-24):** [test-acceptance-index.md](README.md). The older phase-three statuses below record the historical coverage audit; current evidence, current gate commands and installed/merged revision distinctions are in the consolidated index.


Reviewed before phase three (2026-12-23): this is a test inventory, not a new claim of successful execution. Build 17–30 evidence remains in [system-first-local-storage.md](../archive/decisions/system-first-local-storage.md), [file-provider-live-diagnostics.md](../development/file-provider-live-diagnostics.md), [remote-consistency-scan-plan.md](../architecture/remote-consistency-scan.md), and [reliability-validation-roadmap.md](../archive/plans/reliability-validation-roadmap.md).

## One command per layer

```sh
scripts/test-reliability-gates.sh core
scripts/test-reliability-gates.sh protocol
scripts/test-reliability-gates.sh all
scripts/test-reliability-gates.sh live
scripts/test-reliability-gates.sh all --dry-run
```

The current registry makes `--regression-only` a subset of `--all` without smoke tests. Core runs the explicit default and timeline-enabled full configurations instead of repeating the default subset. Focused cases are explicitly called even if they later enter core so they have independent evidence. The core gate uses independently isolated shared-directory fixtures via `test.sh`; it compiles CloudDriveApp (with existing documented CLT/macros skip behavior), not an installed application. It does not run Baidu account/live modes. Protocol uses synthetic loopback services and isolated signed runner, never configured production accounts. It also runs the separately dispatched directory pointer move/pendingMove probe. Optional `CD_TEST_RELEASE_APP` uses actual distribution bridge binaries, not actual installed Finder operations. Tests run serially; first failure stops the gate; stdout/stderr, revision and worktree status plus separate protocol reports are retained under `.build/reliability-gates.*`. Existing fixture scripts clean up their synthetic services; `test.sh` retains failed isolated database directories. Dry-run creates nothing. Live prints a plan only; actual fixture/GUI work requires independent authorization and confirmed build. No pass in core or protocol implies live passed.

## Coverage matrix and gaps

| Previous acceptance | Automated path | Gap requiring completion |
|---|---|---|
| Build 17 native sync/ignore toggles and system-managed storage | `ExcludeSyncRegression`, `IgnoreRuleChangeEventRegression`, `IgnoreRulesWALReevaluationRegression`, `FinderReadAdmissionRegression`, `FileProviderPresentationRegression`, `MinimalNativePreviewRegression` | Actual Quick Action toggles, Finder menu and OS decorations, retain/evict behavior through both app/lifecycle and system UI. Need explicit isolated native matrix, not static anchors. |
| Build 18 six protocol upload/download, intermediate progress, random reads, range faults, resume, concurrent independent sessions | `scripts/test-transfer-contract.sh` includes normal, download-only, stress-only real isolated services; verified assembly, HTTP/WebDAV/S3/FTP loopback faults and native range | Original `test.sh` did not invoke this suite. Use protocol gate. Actual Finder cold partial reads and physical blocks still need separate installed test; durable multipart upload is not implemented. |
| Build 19 real create/save/mount (five live protocols), S3 root prefix and upload receipt correctness | `StandardProtocolProbe`, `StandardProtocolVFSProbe`, `CreateAcceptanceRegression`, `SyncCommitJournalRegression`, `UploadRecoveryWorkerRegression`, `StorageClientDefaultsConditionalWriteRegression` | Actual installed UI domain registration/launch and real vault unlock; FTPS live app not certified. |
| Build 20–22 stale list, rename/move and independent copy | `DirectoryReconciliationRegression`, `VFSMutationRevisionRegression`, `VFSCopyPipelineRegression`, `VFSCopyMovePerformanceRegression`, `StandardProtocolVFSProbe` | Dedicated directory-move real protocol dispatch `CD_TEST_DIRECTORY_MOVE_ONLY=1` now in protocol gate. Finder actual multi-selection and ordinary-copy independent cold reads require live operations. |
| Builds 23–26 version-bound directory rename, historical no-op confirmation and retired identity notification | `--file-provider-state-only`, `ItemAliasStoreRegression`, `EnumerationAnchorRegression`; parser-only `scripts/test-fileprovider-diagnostics.py` | Actual old placeholder disappears without opening it, native Finder rename/delete and cold materialization are daemon behavior. Capture stable IDs, old/new directory pointers, and complete remote inventory. Parser cannot certify daemon. |
| Build 27 old S3/FTP pendingMove recovery | `VFSMutationRevisionRegression`, `StandardProtocolVFSProbe` specialized directory-move, `FileProviderPresentationRegression` | True old installed rows and actual notification state require independently isolated recreation; no refiring original production operations. |
| Build 28 historical FTP old-identity upload receipt and NFS first-create missing target | `UploadRecoveryWorkerRegression`, `SyncCommitJournalRegression`, `PendingUploadRelocationRegression`, `WalLegacyDeduplicationRegression`, `CreateAcceptanceRegression` | Reproduce installed daemon state with isolated synthetic history and physical baseline, prove no duplicate write / exact stable ID, cold read. Prior real evidence is not automatically replayed. |
| Builds 29–30 full/incremental per-vault scanning and directly preselected button | `--vault-consistency-scan-only`: synthetic nested scan, status classes, offline, zero change, checkpoint CAS/high-water/trimmed log, encrypted long-name inventory | Add service entry end-to-end tests for cancellation/incomplete run checkpoint unchanged, concurrent update after captured upper bound picked up next scan, different vault/checkpoint identity and full fallback. Native toolbar navigation and actual selected vault require UI acceptance. No scanner proof of Finder placeholders or full bytes. |
| Phase three same-name identity handoff and namespace dependencies | `--queue-identity-handoff-only`, `--wal-namespace-dependencies-only`, current copy/move/deletion tests | Need real service-level race/cancellation/process-crash tests with opposing ancestor chains, independent sibling progress, same-name generations, late receipts and encrypted directory pointer preservation. Run live matrix only after logic passes. |

## Cases only previously invoked separately

The core gate explicitly runs the namespace/identity/scan, resume, audit activity, WebDAV error audit, stability, File Provider state, Python parser and synthetic Finder matrix-verifier suites; the default runner does not cover all of these. S3 upload/GET range/progress is covered by the protocol loopback gate. `--s3-redirect-audit` still expects a dedicated external fixture port (`CD_AUDIT_S3_REDIRECT_PORT`); its PUT cross-origin redirect rejection should get a self-contained loopback harness before claiming integrated dedicated coverage. Existing S3 GET redirect coverage is not identical. Legacy Baidu real account live tests are intentionally excluded.

## Installed-app fixture limitations

- `scripts/test-finder-live-matrix.py` now verifies source/copy/move/rename/delete, uses `matrix-destination/` rather than ignored `target/`, and requires a successful matching source baseline with unique stable IDs before verifying any operation. Legacy manifests are refused, not changed. Native Finder actions remain manual. Cold verification captures every designated block count before reading; failed pre-read checks prevent hydration. Rename/delete require independently mapped expected encrypted mutations and before/after inventories; no evidence is not a pass. The mapping is provided by independent checks, not derived from encrypted paths.
- `scripts/test-concurrent-fixture-matrix.py` prepares/executes/verifies POSIX operations through File Provider, not Finder UI gestures. Its remote inventory comparison is optional and unique-size fingerprint is expressly not cryptographic path identity proof. For complete phase-three evidence require physical inventory, cold reads and logical stable IDs, independent copy directory IDs, and report failure/incomplete proof separately; a local operation returning is not completion. Five live protocols only; FTPS not included.
- `scripts/scan-live-fixture-consistency.py` and `scripts/inspect-cryptomator-fixture.py` are separate physical evidence gatherers; do not replace full/partial content checks or daemon state. Actual system UI behavior, queued icon transitions, notification delivery and native menu controls cannot be substituted by a mock.
- Never reset Finder domains/metadata to make a case pass; preserve uncertain operations, prior evidence and physical origins. Avoid production service disruption or real vault mutations. Test file/dir/mixed move/copy, additions/modifications/deletions/rename during in-flight transfer, deep trees, independent paths, conflict, network retry and crash with explicit synthetic isolation.


## Selecting the appropriate gate (not every change needs every test)

Choose explicitly from semantic scope and risk; never infer that a high-impact
change is safe to skip solely because the changed filename looks small.

| Change | Required minimum |
|---|---|
| Documentation, comments or pure copy/text only, no executable strings/logic | Review diff and formatting; no core rerun. |
| Presentation-only UI, layout and localized copy | Build relevant app target, targeted UI smoke (both languages if changed); if display semantics, File Provider actions, auth or state mapping change, include focused behavioral regression. |
| One protocol adapter or native bridge | Affected isolated protocol suite (full, range/fault/stress as applicable) plus common transfer contract and encrypted VFS checks; cross-protocol changes require protocol gate. |
| Core sync, stable identity, queue, database/schema, cache ownership, crash/recovery, cryptography or shared abstraction | Full core and protocol gates; new focused behavioral proof for changed invariant; applicable separately authorized live smoke. |
| Formal release with executable or packaging changes | Full automated gate on exact revision/configuration plus signed distribution bridge verification, build/sign validation and authorized live acceptance. |

A package/install repetition of identical already-green source, configuration,
dependencies/bridge versions and build inputs need not repeat full source
tests; retain exact revision/worktree evidence and reports and verify package
signature/architecture. Changes invalidating that evidence require the relevant
gate again. A skipped test remains unrun, not passed. Do not substitute mock
results for live daemon evidence. Use `--dry-run` to review commands.

The scenario-level ledger is [reliability-scenario-matrix.md](../archive/acceptance/reliability-scenario-matrix.md).
Core additionally dispatches the fixed-seed real SQLite queue timeline property
regression; protocol includes the dedicated WebDAV MOVE TCP loopback fixture.
That fixture was independently reported passed for 201/204 without ETag, lost
committed response, stale 412 and normal strong tag (five single conditional
requests, physical source/target content checked). This does not mark the
current integrated gate or other protocols passed; rerun at final acceptance.

### 2026-12-24 — Finder ignore actions and diagnostic overhead

- Explicit context actions are mutually exclusive on an eligible encrypted library file: **Ignore Sync** / **Resume Sync**. Busy, protected, directory, direct-mapping and globally ignored items do not advertise unsupported actions. Existing Quick Action uses the same eligibility and rule-document safety checks.
- Xcode Release local build, followed by a signed local replacement, was verified against the real Finder. macOS still held the old Finder menu cache after the extension was registered; relaunching Finder exposed the new actions. In an isolated CD-Live-WebDAV fixture, Ignore Sync displayed the exclusion decoration and Resume Sync; Resume restored the original menu and preserved stable ID, uploaded state, and plaintext SHA-256. No file content was rewritten by either action.
- The separate CD-QA-Range upload attempt failed with a network timeout and subsequent locked-session retry. This is not counted as a successful upload, nor as evidence of an ignore action failure.
- A two-second CPU sample located repeated NSRegularExpression construction during enumeration. A bounded compiled-expression cache preserves matching semantics. An isolated A/B benchmark over 143 pattern/name combinations and 214,500 comparisons matched all results; 1.805 s uncached versus 0.120 s cached on the development Mac. This measures rule matching, not total Finder latency. Further sampling still identifies database reads in enumeration; no claim of an idle-CPU fix.
- The production logger policy was verified in a Release microtest: discarded messages are not evaluated, 100 identical warnings coalesce to one, and a distinct error is retained. Diagnostic logs are hidden in Release; activity/transfer history remains separate. Optional automated regressions: `IgnoreRulePerformance`, `FileProviderPresentation`, `ExcludeSync`, `Cache`. Full regression and cross-protocol native matrix were not run for this change.
