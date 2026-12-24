# Phase-three mutation and recovery scenario ledger

> **Current consolidated inventory (2026-12-24):** [test-acceptance-index.md](../../testing/README.md). The older phase-three statuses below record the historical coverage audit; current evidence, current gate commands and installed/merged revision distinctions are in the consolidated index.


Status: **coverage audit, not proof that today's candidate has passed**. Scope is
CloudDrive's supported standard-protocol file model and both legacy/WAL queues.
Each row is a required risk class, not a Cartesian claim of all possible OS,
network and external-client schedules. Use retained logs for the exact source
revision and configuration. An empty queue is a valid initial state: list,
preview, download, edit, rename, move, ordinary copy, replacement and deletion
must all work without an existing pending task or an upload preceding them.

Legend:
- **Existing automated**: named product regression or isolated real protocol
  fixture; run through core/protocol before marking current candidate pass.
- **Prior live evidence**: installed build 17–30 recorded in
  [file-provider-live-diagnostics.md](../../development/file-provider-live-diagnostics.md) and
  [reliability-validation-roadmap.md](../plans/reliability-validation-roadmap.md); not
  necessarily proved for current uncommitted candidate.
- **Added, not yet run**: test source exists; must compile and execute first.
- **Gap / planned**: coverage incomplete; do not treat as pass.
- **Unsupported / external**: product limitation or OS/remote behavior not proven
  by synthetic tests. Explicitly document if excluded from this release.

## P0 — data loss, wrong identity, overwrite, duplicate mutations

| Scenario ID | Initial state and perturbation | Required invariant | Product regression / gate | Candidate status or missing layer |
|---|---|---|---|---|
| MUT-001 | Clean synced file, empty queue: rename / move / replace / delete | Exact identity, version condition, no obsolete path, correct empty→pending→confirmed or conflict, unchanged other data | VFSMutationRevisionRegression, UploadPipelineETagRegression, DirectoryDeleteRegression, MoveWALRegression, StandardProtocolProbe | Existing automated; prior live rename/move/delete. Actual UI/remote conflict cross-combination pending. |
| MUT-002 | Cloud-only file, empty queue: copy/move/rename/replace/delete | Metadata-only move; copy produces independent bytes/identity; hydrate only when needed; safe stale condition | VFSCopyPipelineRegression, VFSCopyMovePerformanceRegression, FinderReadAdmissionRegression, VFSFileMoveProofRegression, StandardProtocolVFSProbe | Existing/added product tests; prior cold-copy live evidence. Exact cloud-only replace and repeat read during transfer need more live cases. |
| MUT-003 | Local-only/ignored file or directory (including partially created remote collection), queue empty or pending | No forbidden remote write, correct local-only state and no fake uploaded icon; only own safe partial artifacts reclaimable | VaultIgnoreGateRegression, ExcludeSyncRegression, IgnoreRuleChangeEventRegression, EncryptedVFSDeleteTombstoneRegression T-D8b, diagnostics parser | Existing automated; prior Quick Action/ignore native evidence. Mixed ignored+synced multi-selection at boundary still planned. |
| MUT-004 | New pending create/edit, unclaimed/inflight; rename/reparent during PUT and late response | Preserve exact accepted payload/gen/stable ID; no new-name revival, correct dependent target | CreateAcceptanceRegression, PendingUploadRelocationRegression, SyncCommitJournalRegression, UploadRecoveryWorkerRegression | Existing automated; prior FTP/NFS receipt recovery live. Divergent multiple later moves + multiple concurrent clients planned. |
| MUT-005 | A uploaded, deleted, B/C same-name re-create; old A response arrives after replacement | No old tag on B/C, no delete/overwrite of new identity; retained unknown ownership | QueueIdentityHandoffRegression, WALNamespaceDependencyRegression, VFSFileSlotOverlayRegression, QueueTimelinePropertyRegression | New seeded property added; **not yet run**. Existing isolated deterministic tests; repeat same-slot live gate pending. |
| MUT-006 | Same owner multiple saves/deletes; cancellation before/after claimant; restart in sending | No accepted task lost, claimed uncertain state never blind retry; same-owner revision only; independent lane progress | QueueTimelinePropertyRegression, QueueSchedulingRegression, SyncStateLifecycleRegression, DeletionProofRecoveryRegression, WALCrashRecoveryRegression | New property added, not yet run; existing deletion proof regressions. |
| MUT-007 | Uncertain directory deletion after any subset of descendants committed; parent already absent but another descendant still present | Hold persistent pendingDelete and prove exact root/descendant/physical content absence, no repeat DELETE, no unrelated tombstone cleanup | EncryptedVFSDeleteTombstoneRegression T-D6/D8, DeletionProofRecoveryRegression, DeleteTombstoneWALRegression, TombstoneCleanupRegression | Existing automated. Real protocol fault at each individual sidecar/collection/parent response pending. |
| MUT-008 | Clean directory move/rename overlapping ancestor/descendant; opaque encrypted path; child create/delete/modify during acceptance | Serialize intersecting namespace boundaries; stable dir ID, actual parent chain, no copied pointers, unaffected siblings not blocked | WALNamespaceDependencyRegression, VFSMutationRevisionRegression namespace fixture, DirectoryNamespaceMutationLease source, StandardProtocolVFSProbe directory move | Added product coverage; exact parallel multi-process crashes and every ancestor relation still planned. |
| MUT-009 | Ordinary copy files/directories/deep/mixed while some children move/delete/edit/add, target same-name or nested inside source | Independent new IDs and bytes; no cycles/name takeover, no lost accepted local data, precise ordinary-copy semantics | VFSCopyPipelineRegression, VFSCopyMovePerformanceRegression, VaultDirectoryStructureRegression, StandardProtocolVFSProbe | Existing automated and prior live simple copies; complex overlapping source/target child writes not fully proved. |
| MUT-010 | Replace/rename/move with destination occupied by unrelated object (same or changed ETag), exact source changed by second client | No destination overwrite without accepted conditions; retain original and conflict copy when configured | VFSMutationRevisionRegression, MultiDeviceConflictRegression, StorageClientDefaultsConditionalWriteRegression, IndeterminateMutationRegression, StandardProtocolProbe | Existing automated, capability-dependent protocol real fixture. External non-cooperating clients not controlled by local locks; conflict behavior requires live fault testing. |
| MUT-011 | No queue; external client renames/deletes/recreates during slow listing or scan | Old listing cannot resurrect retired identity; no false missing from error; notify exact old ID, never current replacement | DirectoryReconciliationRegression, EnumerationAnchorRegression, EnumerationSyncItemsRegression, ItemAliasStoreRegression, FileProviderPresentationRegression | Prior build26 live old-placeholder removal; current live daemon acceptance pending. |
| MUT-012 | Cloud-only/clean local cache, strong ETag changes/weak version/metadata mismatch; read while new upload active | No stale cache as current, dirty byte protection, exact identity/proof or remote fallback, no read of wrong generation | VerifiedCacheProofRegression, CacheIntegrityRegression, FinderReadAdmissionRegression, VFSReadRangeDefaultRegression, ContentRevisionRegression | Existing automated. Real cache materialization during concurrent write from another process + disconnect/version rollover still planned. |
| MUT-013 | Lease owner failure / process crash / same name collision across clients during remote stage | No orphaned visible transaction artifact in encrypted root; unresolved own/foreign lock fail closed; release on qualified finish | ReleaseHardeningRegression, LeaseFailSemanticsRegression, ProtocolSecurityRegression, StandardProtocolProbe, test-storage-protocols.sh physical root checks | Existing automated. Live lease races at each fault stage pending; non-cooperating external clients cannot be forced to honor lock. |
| MUT-014 | Cross-vault same display name/stable ID strings, different key/endpoint | No revision/payload/cache reuse; decrypt only right key; no source deletion until independent destination confirmed | QueueTimelinePropertyRegression cross-vault tag, DriveVaultCountIdentityRegression, VerifiedCacheProofRegression, CryptomatorInteropRegression, CryptoSecureTempRegression | Queue property added, not yet run. Cross-vault actual app move/copy/drop failure and key mismatch matrix not proved; treat as independent copy+delete only if supported. |
| MUT-015 | Dirty/synced files and directories with Unicode composed/decomposed form, case aliases, reserved and long names; same slot reused | Backend semantics respected; exact collisions reject or conflict, never alias accidental object; c9s sidecar and pointers atomic | CryptomatorLongNameRegression, CryptomatorLongNameDeflatePaddingRegression, ReconciledNamePlaintextRegression, PlaintextParentPathNestingRegression, VFSFileMoveProofRegression, VaultDirectoryStructureRegression | Existing/added. Full NFC/NFD, case-insensitive NAS vs case-sensitive S3/WebDAV, external alias and repeated rename tests incomplete. |
| MUT-016 | Multi-select 1/many files, 1/many directories and mixed, nested depth; add/change/remove during operations | No phantom all-or-nothing assertion; each accepted item durable; confirmed results and retained failures accurately separated | test-finder-live-matrix.py + synthetic verifier; test-concurrent-fixture-matrix.py; VFSCopyPipelineRegression | Prior build22/26/27 15/45 clean combinations; phase-three live concurrent combinations not yet run. GUI batch boundaries and POSIX callback delivery differ. |

| MUT-017 | Accepted encrypted mkdir with a new UUID; existing empty/unknown/foreign pointer wrapper, concurrent external creation, same-name old root lineage | Reserve content and entry exclusively; only accepted UUID with exact prior member revisions can resolve uncertain pointer; preserve unknown members and unrelated owner D | ManagedDirectoryCreateJournalRegression, ManagedDirectoryCreationFormatRegression, ActualDirectoryAcceptanceRegression | Thirteen durable worker phase/contended cases added using real SyncService, CryptomatorFormat and SQLite with synthetic transport; source parse passed; final execution pending. Format and actual app admission remain independent gates, not inferred from this worker fixture. |

## P1 — recovery, fault and observability boundaries

| Scenario ID | Failure / initial transition | Required invariant | Product test / gate | Candidate status or gap |
|---|---|---|---|---|
| REC-001 | Crash after accepted payload but before metadata, after legacy/WAL prepared, after activation | Recover durably or retain review; no stale source identity, no accepted bytes discarded | CreateAcceptanceRegression, AcceptCreatedAtomicityRegression, SyncCommitPipelineRegression, SyncCommitJournalRegression, SyncSaveAcceptanceWALRegression | Existing fault injections, current gate pending. True process kill at every boundary not exhaustive. |
| REC-002 | Crash before request, after request lost success, receipt persist fault, after VFS metadata, WAL and legacy completion | Positive-content proof only, durable local completion, no extra PUT, late receipt cannot mutate replacement | UploadRecoveryWorkerRegression, WALCrashRecoveryRegression, SyncCommitJournalRegression, UploadVerificationRegression, QueueTimelinePropertyRegression | Existing automated + added property (not run). Prior historical FTP/NFS live. Actual worker/cross-device response-loss fixture planned. |
| REC-003 | Move/rename conditional request lost response or partial c9s directory entry mutation; old/new pointer proof | Exact original/new identity and content/namespace; never broad revert; uncertain state retained | IndeterminateMutationRegression, VFSMutationRevisionRegression, VFSFileMoveProofRegression, StandardProtocolVFSProbe, test-webdav-move-loopback.sh | Dedicated WebDAV TCP fixture independently passed five 201/204 no-tag, lost committed, stale 412 and normal tag cases with physical byte verification (reported); final integrated gate and other crash boundaries pending. |
| REC-004 | Network disconnect, throttling/retry-after, transient 5xx, auth/permission change, reconnect with another revision | Respect retry-after, no false 404, bounded read proof, no unbounded retry loop/implicit mutation | ProtocolSecurityRegression, WebDAVBoundaryRegression, CurrentETagAuthPropagationRegression, RateLimitStatusRegression, NetworkRecoveryWALRegression, DeletionProofRecoveryRegression, test-transfer-contract.sh | Existing loopback and driver stress; per-protocol mutation response-loss plus fault proxy phase-three pending. |
| REC-005 | Disk full, SQLite corruption, file permission failure, staged payload missing or changed, interrupted journal decoding | Fail closed, no lost only copy, DB rollback, operator-visible warning, no unsafe cleanup | SQLiteTransactionRegression, SyncDatabaseCorruptionRegression, JournalDecodeFaultToleranceRegression, CacheEvictionRobustnessRegression, UploadIntegrityPipelineRegression, ResumeAtomicityGuardRegression | Existing representative fault tests; real ENOSPC/permission at *each* boundary (create/edit/move/delete/receipt/finalize) not exhaustively tested. Use injectable isolated fixture rather than consuming system disk. |
| REC-006 | Read/open during upload, download cancellation/slow response/weak validator, then remote replacement | Verified chunks only, no stale bytes or allocation false claim; cancellation never registers full successful file | RemoteDownloadResumeRegression, VerifiedCacheProofRegression, MinimalNativePreviewRegression, FetchProgressRegression, CryptomatorRandomAccessRegression, test-transfer-contract.sh | Existing byte/fault gate; live cold partial range while another client changes version pending. |
| REC-007 | Switch vault, unlock/lock, reload ignore mid-request, domain removal | No stale worker writes wrong vault, data and key ownership checked; safe locks release on actual process exit | VaultLockUnlockRegression, VaultUnlockFailClosedRegression, MountUnlockRegression, IgnoreRulesReloadRegression, DomainRegistrationRegression, DomainSecretChannelRegression | Existing representative tests; multi-vault with in-flight mutation and repeated domain lifecycle explicit matrix pending. |
| REC-008 | Full scan, checkpoint in same/different vault, events after upper bound, failure/cancel/unreachable path | No missing entries invented; checkpoint advances only after successful full interval; newer events preserved, independent vault | VaultConsistencyScanRegression, CheckpointCorruptionRegression, remote-consistency-scan-plan.md | Prior build29/30 full/incremental live metadata acceptance. Actual service entry cancellation/incomplete checkpoint and toolbar/UI missing automation. |
| REC-009 | Application/extension crash, delayed callback, retired anchor and notification under same-name recreate | Old stable ID retired exactly once logically; may re-deliver until ack, no new replacement tombstoned | ItemAliasStoreRegression, EnumerationAnchorRegression, FileProviderPresentationRegression, QueueTimelinePropertyRegression | Existing tests, prior build26 live. Actual daemon restart/reordering and placeholder auto-removal still separate smoke. |
| REC-010 | Native system-only state: ignored, uploaded but not downloaded, failed read, old exclamation, cold materialization | Accurate native icons; no false remote success; logs preserve stage/identity, not credentials | FinderReadAdmissionRegression, FileProviderPresentationRegression, AuditActivityClassificationRegression, DeletionProofActivityRegression, test-fileprovider-diagnostics.py, test-finder-live-matrix-regression.py | Existing mock/parse tests; native UI and physical allocation acceptance requires actual Finder, not programmatic mock. |

| REC-011 | Crash or uncertain response at content reservation, backup/name publication, entry reservation and pointer dispatch; pointer absent/present/changed after reopen | Re-open exact persisted phase; unknown occupied earlier members retained; retry conditional publication only on exact absence; exact original pointer plus recorded backup/name tags resolves lost pointer acknowledgement without duplicate PUT | ManagedDirectoryCreateJournalRegression, ManagedDirectoryCreationFormatRegression | Synthetic fault transport exercises product phase/format code, not process kill or real server request faults; final integrated test pending. Exact pointer + missing backup repair is a separate typed Format proof, not permission to adopt an unknown wrapper or stale prior backup revision. |

## Submission gates and unimplemented scope

1. Run current source focused queue/identity/namespace/move proof, then both
   extended core branches and six isolated protocol gates (including actual
   directory pointer qualification, large/random range, retries and concurrency).
2. Record exact current test evidence and failures. Fix demonstrated defects
   with invariant tests; do not massage tests to match incorrect product behavior.
3. After signed build and independent authorization, run isolated live matrix
   first on one file operation, then file/dir/mixed, then concurrent network
   faults. Record stable IDs, remote encrypted paths and hashes, cold block proof,
   actual Finder state, queue/WAL/receipt states, and independent path progress.
   Missing physical or identity evidence is incomplete, not a successful result.
4. Keep explicit exclusions: FTPS installed-app live is not yet certified;
   external clients are not subject to local mutex/transaction semantics; native
   wastebasket recovery/server-side instant copy/durable multipart upload are
   not included in current contract. Exhaustive arbitrary interleavings or all
   OS failures are impossible to prove from finite tests. User data is never a
   fault-injection fixture.

Property regression QTP (MUT-005/006/014) uses 12 fixed seeds against actual
OfflineSyncQueue SQLite API, not against a substitute storage implementation.
The isolated runner previously passed all 12 seeds / 252 accepted intents; final same-source re-run remains required.
The oracle tracks **only** accepted IDs, per-slot ordering, identity and version
handoff. Explicit synthetic confirmed receipts are not evidence of network
durability. First violated invariant reports seed and shortest observed action
prefix and preserves the isolated database. Broader randomized external-client
and overlapping tree scheduling must operate against product VFS/storage in a
dedicated isolated fixture and report the observed outcome, not a fake model's
success. No random unbounded destructive actions on a real vault.

## Fixture-preview admission boundary (v26)

| Case | Verified behavior | Release boundary |
|---|---|---|
| Prior hidden A delete, different stable B reuses same slot, B edited then outer root deleted; prior nested root delete and same-name directory recreated | v23 build6 and v24 actual legacy synthetic VFS/queue pass: old A retired before B PUT, B first payload verified before replacement, excluded old owner contributes explicit predecessor only, independent D preserved. | Actual five-protocol installed fixture validation still required. |
| Older independently hidden delete already in unknown/failed state **before** a new outer root is accepted | Current admission refuses conservatively and retains old accepted identities, local payload and queue. If outer root was previously accepted, its dependency remains blocked until exact old confirmation. | Not uninterrupted admission for the pre-existing unknown/failed case; follow-up requires a lost-receipt cold-reopen fixture before increasing scope. |
| Non-cooperating external process writes dirty source bytes while application-internal VFSLocalCopy falls back to FileManager.copyItem (rather than APFS clone) | Stage is fsynced and independently accepted, so later source changes cannot alter completed copy; however fallback currently lacks a pre/post inode, mtime and size proof while copying. | Not proven against a concurrent outside writer during fallback. Finder ordinary copy receives system-supplied staged bytes via PendingContentStager/acceptCreatedFile, a separate path. Use deterministic concurrent-write/fallback reproduction before extending source validation; do not infer a passing Finder fixture proves app fallback atomicity. |

### Latest integrated evidence (v28 candidate)

Debug isolated runner SHA-256
`cc372628a581f5e295973aa597e9487f5b6a6210c0f9251f94092718d6433409`.

- Default OFF full reliability suite EXIT 0, including ordered upload with
  actual persistent stable owner, retained unknown identity, dirty local copy
  independent accepted payload, safe original-content-first shortened delete,
  exact cancellation, and full old compatibility regressions.
- Exact same runner ON and OFF online-browser suite EXIT 0. ON covered claimed
  upload replacement/delete/recreation, long-name MOVE/delete, hidden target
  owner release, settled/pending nested directory delete, folder MOVE and
  move-in/out deltas, excluded-owner prior delete then same-name successor
  and parent delete, independent D. Both modes rejected wrong active vault
  before mutation; no real vault accessed by synthetic fixtures.
- Release admission policy tested independently: ordinary OFF, exact five
  fixture UUIDs only in compiled fixture release, runtime environment ignored,
  debug runner opt-in modes, Package.swift Release-only condition.
- Same frozen v28 runner extended `--regression-only` also EXIT 0
  (All storage & reliability regressions passed). Final actual six-protocol
  tests and installed fixture-only release tests are separate gates. NFS test server crash is preserved as distinct failure
  evidence; accepted unknown operation must not be blindly reissued.

## Build31 installed fixture findings → v29 source correction

- WebDAV, S3 and FTP mixed multi-selection moves: files relocated and their
  plaintext hashes matched; directory b retained original parent pointer,
  no corresponding durable queue/WAL acceptance, Finder showed pending/error.
  Actual system callbacks included directory parent change plus modification
  time/structure notification (`parentID|mtime|structure`), not a standalone
  file edit. Directory-only relocation companions now enter the typed,
  version-validated namespace route; file timestamp-only mutation, supplied
  bytes with unsupported flags, and unknown metadata combinations remain
  rejected. Requested incidental directory modification time is not applied
  as a content mutation.
- NFS accepted root remained committed/attempted=0 in both queue tracks during
  repeated 6–11-second File Provider connection lifetimes. Unified logs show
  actual successful local-cache unlock, OS last connection invalidation and
  VFS lock, while optional remote reconciliation ran before claim. FTP/SMB
  later logged confirmed file transfers at subsecond/low-second latency, so
  delay before claim is distinct from transport throughput.
- Worker update: no unstructured init scan races configure; exact residual
  and operation recovery guards retained. The consumer starts accepted work
  before optional reconciliation. Four actual claims or three seconds of
  elapsed batch work yields to optional maintenance, preserving throttling;
  idle return runs deferred reconciliation. Cancellation does not mark a
  scan successfully completed. Actual isolated scheduler test verified first
  confirmed write precedes blocked scan, another vault drains six writes and
  performs bounded scan, canceled short session does not replay original.
- This does not retain new host-side decrypted sessions or unlock previously
  locked real vaults. Installed fixture retest must show the actual callbacks
  and queues converge; no manual reconciliation of the old corrupt-looking
  presentation is used as a substitute.

v29 isolated runner SHA-256
`1ac73f12b7333db873209459bbe17002e736576bedc10421b6b562902cd63cf8`:
default and extended full OFF both EXIT 0; File Provider state dynamic route,
ON and OFF actual online-browser suites, and exact work-first reconciliation
regression all EXIT 0. Six-protocol full and transfer and targeted NFS stress /
pool recovery passed. Initial combined stress still returned a conservative
SMB transaction lease contention 423; separate deterministic holder/contender
test passed with no blind lease removal. Retain failure evidence separately.
The installed fixture-only build32 needs fresh native Finder callback/pointer
and accepted-root scheduling verification; the source-only gates do not imply
that result.
