# Cryptomator Format 8 shortened-file mutation proof

Status: read-only proof API and isolated regressions; managed slot timeline remains
disabled. Ordinary content MOVE must not accept a shortened source just because
the physical path ends in `contents.c9r`. No real vault mutation has been run.

## Layout and proof

The actual file layout is derived by CryptomatorFormat from the authenticated
plaintext name and stable parent directory. Ordinary files have a single
encrypted `.c9r` object. Shortened files have a SHA-1 encoded-name wrapper
`<hash>.c9s`, containing exactly `name.c9s` (canonical UTF-8 ciphertext name)
and `contents.c9r` (encrypted content). A directory pointer has different
members and must not enter this path.

`ManagedFileMoveLayout` derives paths and canonical local-address mapping without
using the local owner key as a transport path. `captureManagedFileMoveProof`
uses the exact format-configured storage endpoint: strong accepted source
contents revision, current exact content size, pinned source sidecar revision,
canonical sidecar bytes, exact source wrapper member set, and target parent
existence. Target file or even an empty/name-only target wrapper is a conflict,
not permission to adopt another writer's incomplete object. Source ciphertext
is streamed to a **temporary** file and hashed with bounded memory so ambiguous
future outcomes may compare bytes, not assumed ETag equality after MOVE.
Source and target are rechecked after hashing; preflight itself is not an
atomic remote lock. No managed move uses this API in production yet.

## Durable move protocol (required before enabling)

1. Under the existing short local namespace admission, persist exact vault,
   stable owner, operation generation and monotonic acceptance sequence, source
   and target layouts, expected source revision or exact PUT predecessor.
   Never acquire a global network lock while admitting local work.
2. Worker waits for exact predecessors, then captures and persists the proof
   before first remote mutation. Generic server capabilities must be checked
   for bounded pinned reads and conditional target creation/MOVE or durable
   conditional copy/delete. A freely changing HEAD is not accepted baseline.
3. Acquire a source/target scoped transport transaction, where supported.
   Persist an exclusive source-scoped external plan before target creation.
   If a shortened target is required, reserve wrapper exclusively, create
   `name.c9s` conditionally, and record that exact sidecar receipt. Existing
   target wrapper is not automatically ours; only an exact retained intent is
   allowed to resume its own target. A collision or unrelated member aborts
   without overwrite.
4. Transfer content using the pinned accepted source revision. Prefer a
   transport's atomic conditional MOVE; S3 or any copy/delete backend requires
   its own durable proof of exact target bytes before conditional source delete.
   For ambiguous response, read source and target under the retained plan and
   compare the complete ciphertext SHA-256 and length, with fresh strong
   response validators. If proof does not identify exactly one accepted
   generation, retain both versions and the plan. Do not relaunch blind MOVE.
5. Verify target contents and target sidecar; mark content transfer confirmed
   and persist target revision. Then, only under an appropriate cleanup
   transaction, remove the original sidecar with its captured exact revision,
   and remove the source wrapper with an empty-only operation. If new members
   appear, do not recursively DELETE; preserve source and target and keep the
   cleanup phase unknown. Process termination between each stage must resume
   from persisted receipts, not from filename alone.
6. Confirm stable local owner receipt and release the exact source/target
   slot dependencies only when all required phases have converged.

This is explicitly a phased commit, not a multi-object atomic transaction.
Standard network protocols do not universally provide a transaction covering
a wrapper and two members, especially against independent Cryptomator clients.
Where exact reservation, version-pinned reads, and safe cleanup cannot be
proved, keep the existing shortened managed-MOVE refusal instead of claiming
support. Do not emit auxiliary files inside a Cryptomator vault. A target
slot with an unresolved prior local owner needs an explicit sequence dependency
and must not be treated as physically vacant merely because it is hidden.

## Existing shortened DELETE safety fix

Existing DELETE used a new listing's content ETag instead of the accepted
caller's ETag, and could delete the name sidecar before the contents. Standard
versioned drivers now reject nil, malformed, mismatched content revision or a
missing/unrelated/unversioned sidecar before any mutation. Pinned sidecar bytes
must authenticate the wrapper hash (including the historically supported
unpadded spelling). Conditional contents DELETE uses the original accepted
revision, not a fresh HEAD. Only a confirmed successful content DELETE permits
conditional sidecar cleanup. A lost content response retains the sidecar, and a
subsequent attempt cannot infer ownership from name-only wrapper.

Empty wrapper cleanup uses the driver's safe empty-only primitive rather than
recursive DELETE. The deterministic external stage name is keyed by exact
wrapper and accepted contents revision under the vault's transaction namespace.
New contents appearing during cleanup must remain; if the observed sidecar was
removed, best-effort restore canonical sidecar bytes via conditional create,
never overwrite. External clients do not honor local leases; no multi-object
atomicity is claimed. A crash or cleanup failure may leave an empty wrapper,
name-only wrapper, or isolated cleanup stage: do not mark the deletion confirmed
from contents absence alone. The format now exposes separate immutable ShortenedDeletionProof preparation, contents deletion, and exact sidecar/empty-wrapper cleanup methods for the durable per-operation journal. The worker must persist the proof before dispatch and must not advance contents confirmation on a changed or uncertain existing object. Unknown states remain visible for verification until the durable integration is validated. Historical
unversioned local adapter behavior is retained separately; none of the supported
six versioned network drivers can use that fallback.

## Isolated regression scope

`--online-browser-only` includes `VFSFileMoveProofRegression`: four layouts,
exact pinned content hash and name bytes, persistable proof, occupied target
including empty wrapper, wrong delivered validator, source changed during
capture, foreign/missing/wrong/weak sidecar, zero read-only mutation attempts,
conditional stale/nil delete refusal, successful ordered valid delete, lost
response/replay, concurrent new occupant, and failed wrapper cleanup. The
fixture is an in-memory, revision-aware storage driver, not evidence of actual
remote protocol atomicity.

The synthetic phase regression serializes the exact proof, loses the contents response, observes absence without a second DELETE, resumes exact sidecar cleanup, rejects a revised sidecar/new occupant, and resumes an interrupted empty-only wrapper cleanup. A new name ETag is never substituted for the persisted one.

## Phased file MOVE API (implementation, not production admission)

The format and SyncVaultAccess interfaces now expose the planned phases. The
proof and operation-scoped plan are Codable contracts (no opaque local key used
as transport path). A source-scoped marker lives in the external transaction
area, includes a unique accepted operation ID and immutable ciphertext-only
proof, and can recover a lost marker response by exact pinned bytes. Native
SMB/FTP/FTPS/NFS adapters map this internal marker into their already qualified
external transaction root; ordinary logical APIs still reject reserved names.
A cooperating competing operation cannot adopt another operation's marker.

The target reservation uses exactly one exclusive MKCOL (WebDAV), conditional
directory marker (S3), or native MKD/mkdir within the qualified mutation lease
(SMB/FTP/FTPS/NFS). Existing empty wrappers are not evidence of ownership.
Target name publication is conditional create; its actual strong receipt, not
a matching current HEAD, is the next phase authority. Content publication uses
an independently verified, revision-pinned ciphertext snapshot and conditional
create-if-absent; it returns the exact verified target ETag without deleting
the original. Source DELETE is a separate phase after durable target receipt
and read-back proof. Thus a failure on target publication retains source; a
changed destination or source retains both; source-sidecar cleanup uses the
immutable original sidecar tag and refuses cold blind retry. The final marker
may be removed only after exact target content and complete source
contents/wrapper/cleanup-stage absence are confirmed. The phases must be
driven by a durable caller; the production admission remains off.

For native filesystem protocols, qualification and operation locks protect
cooperating clients and verify exact revisions; FTP/NFS transport rename and
unlink do not supply a universal compare-and-swap against independent writers.
No claim of arbitrary external-client atomicity or identical physical object
identity from a SHA/content ETag is made. Unknown occupied destinations without
the operation's returned publication receipt remain recoverable conflicts, not
permission to delete the source. A cold unknown wrapper reservation or target
sidecar write also cannot adopt a current matching object merely by path.
Operation-scoped ciphertext remains in the local 0700/0600 retained payload area until the exact durable completion receipt is recorded. Recovery of a publication-before-journal crash must re-read the pinned original source and verify the same snapshot SHA, size, file identity, and permissions. A different operation UUID or unrelated local file cannot be adopted.

The standard isolated per-protocol deep fixture now exercises short→short,
short→long, long→short, long→long across different encrypted directory IDs,
small and >1MB payloads, independent client plan exclusion, exact target
receipt, source cleanup, and cold decrypt of the destination. It is additional
to the deterministic fault-injection unit regression, and is not evidence of a
real deployed Finder workflow until executed and verified.

## NFS mounted-context lifecycle and Lower-layer pre-verification

The original stateless NFS bridge mounted and unmounted the export for every
operation. Under 3,510 repeated read-only operations against a fresh isolated
unfs3 fixture it exhausted server connections (mount POLLHUP / errno 14);
remote operations were not dispatched. This also blocked recovery of the
shortened-file move cleanup. The native bridge now exposes explicit mounted
session open/execute/close. Each immutable endpoint/export/UID/GID client has
at most four exclusively borrowed contexts; waiters do not occupy a blocked
worker thread, idle contexts are reaped, transport and cancellation failures
discard the context, and automatic reconnect is disabled in libnfs. A bounded
retry is permitted only before dispatch, never on an unknown mutation result.
The old one-shot bridge ABI remains available for comparison.

Reproducible isolated checks:

- `scripts/test-nfs-mount-lifecycle.py`: compare the old one-shot bridge
  and `--pooled --count 6000`, using an isolated export.
- `scripts/test-nfs-pool-recovery.sh`: compiles against already built
  modules; prepares a fresh labeled NFS container on loopback only, performs
  6,000 shared-client parallel stat calls, pauses that container (never a
  production service), verifies four failures preserve existing local output,
  unpauses it, and confirms exact strong-revision full/range retrieval by the
  same client. The evidence directory is retained. This does not claim
  dispatched mutations are safe to replay.
- `scripts/test-standard-deep-standalone.sh all`: compiles the existing
  deep contract test against a hashed set of built lower-layer modules, and
  exercises six actual disposable protocol fixtures. This does not replace
  the complete integrated Sync, File Provider or Finder acceptance.

Observed isolated NFS results (2026-12-23 local): 6,000 mounted-context bridge
requests in 4.242 s, fresh independent mounts healthy; three rounds of four
shared-client real IO workloads passed; all 18 deep fixture cases and physical
vault-root cleanliness passed after correcting the competing operation fixture
to use its own proven immutable payload. Wrong-UUID snapshot use is explicitly
rejected. The controlled pause/reconnect probe passed all four checkpoints,
including pinned bytes after reconnect; its evidence archive is
`/tmp/clouddrive-nfs-pool-recovery.EXAMPLE`. No production vault was
used or software installed.

The subsequent six-protocol lower-layer run completed with strict
`protocols=6 failures=0`: WebDAV, S3, FTP, FTPS, SMB and NFS each passed all
18 deep tests, plus five physical/foreign-lock preservation checks (113
total). Runner SHA256
`d118126a46b5bbbc20244bbd3a84b6f98c238cf686920783b0d96750f4f2da74`;
the input object and test source hashes were verified before/after linking.
Evidence: `/tmp/clouddrive-standard-deep.EXAMPLE/components.sha256`,
`/tmp/clouddrive-standard-deep-six-complete.log`. The earlier five-protocol
standalone run omitted WebDAV because it uses an in-process loopback fixture;
it was not counted as a complete run. The standalone runner now rejects any
unexpected number of exercised protocols. This is independently verified
driver/format behavior; the exact subsequently integrated application build
still requires its own regression and installation gate.

## App/VFS admission integration (experimental gate remains OFF)

Long-name MOVE now uses the durable same-owner file-slot acceptance when the
test-only feature is enabled and either source/target format layout is
shortened. The exact source and target paths are independently re-derived
from parent directory identity and encrypted name, and the backend must
support managed file move phases. A previously classic canonical owner is
enrolled in a slot only during journal replay, in the same VFS transaction
that projects the accepted MOVE. Rejection rolls back enrollment. Old owner
identity, previous ciphertext path evidence, and pending PUT predecessors
remain separate from the target canonical ID. The unchanged production OFF
gate keeps existing ordinary behavior.

The independent target-slot projection contract accepts only a fully captured
set of exact hidden object/stable identity/deletion-token/path proofs. A
captured token may already have retired when replayed; a new or changed token
cannot be adopted. The associated service must still persist exact
predecessor graph dependencies and verify remote target absence. This
contract alone does not enable admission into an unresolved target slot.

The v17 production-gate-OFF app regression passed (including the negative
missing/forged hidden token tests, rollback of classic enrollment, exact
retired proof replay, and replacement owner survival). The three actual
legacy long-name routes are separately registered for test-only ON:
unclaimed classic short→long→modify, settled long→long→queued long→short,
and settled classic long→long→delete, with stable ID/decrypted bytes and
physical obsolete-wrapper absence assertions. Their ON execution remains
a separate acceptance step, not inferred from the lower-layer results.

### Confirmed v21 app/legacy worker result

The actual test-only ON app/legacy consumer regression now passed with
`--online-browser-only` and the independent directory MOVE gate OFF,
runner SHA256
`1c85770e6c5db6a856a49bb75970b8064e716bcfb2b16f2a806ee95599f5c255`,
evidence `/tmp/clouddrive-v21-file-target-on.log`. The three normal
classic/pending/settled long-name paths above all converged, and the explicit
missing upload-verification negative case retained source, target, and
operation-owned ciphertext without inventing a successful receipt. The
initial fixture failure was the deliberately unsupported/default nil
upload-verification witness; the fixture now uses a real revision-pinned
read of the delivered bytes, compares exact bytes and SHA256, and rechecks
the strong revision. The follow-up finish failure for a removed wrapper
was corrected by normalizing only exact not-found/HTTP 404 into absence;
permission/network failures retain the plan and target. The deterministic
four-layout regression now tests those absence modes explicitly.

### Exact prior target release in file MOVE

The typed target proof is now persisted in the move intent and cross-slot
dependency graph. Every captured hidden token binds to its original exact
delete operation, generation, stable identity, path, and acceptance
sequence. An empty managed slot with a pending move-out, including a
same-owner pending move-back, requires that exact prior MOVE-out; unrelated
unresolved target authorities must not be silently adopted. All unresolved
target path operations must be covered by the transitive ancestors of an
accepted release. Explicit edges are installed in the same transaction as
the prepared MOVE, and verified on replay. The worker requires each
captured prior release to be confirmed (not cancelled or unknown), then
the normal protocol/format path independently requires actual target
absence and no-overwrite publication. Source/target receipt phases remain
immutable.

v21 actual legacy consumer fixtures passed:
- old B hidden delete accepted, replacement A MOVE and edit queued
  independently, then exact B release before A ciphertext and modified
  bytes become authoritative; independent D completes;
- same-owner pending move-out/move-back chain and final delete;
- external replacement after B confirmed release while A worker was held
  by its source lease, preserving source A and external ciphertext;
- actual old B DELETE committed but reply lost and exact absence withheld,
  leaving A unclaimed while D completes. Reopening persisted real
  queue/VFS/service stores still cannot claim A without B's confirmation;
- wrong/missing hidden target token rollback and retired-token replay,
  with stable replacement identity surviving old-owner removal.

The production file-slot feature remains disabled until the final integrated
application/Finder acceptance gate. No production vault was changed or
application installed in these tests.
