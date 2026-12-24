# Cryptomator Format 8 settled directory pre-admission proof

`CryptomatorFormat.prepareSettledDirectoryDeletePhysicalProofs(snapshot:operationId:)`
is a **read-only** pre-admission operation. The VFS supplies exact accepted
owners and their current canonical presentation, plus a preallocated operation
UUID. The result must be persisted with that acceptance before any physical
mutation. Later reads can validate but may not replace captured revisions or
add collection members to the plan.

- Re-derive each encrypted file/directory name and each hashed content directory
  from the recorded parent, name, and actual Cryptomator directory ID. Stable VFS
  identity and Cryptomator ID are distinct: directory pointer bytes must equal
  the latter; the former binds the durable owner.
- A complete finite rooted tree is required; ROOT, a configured root namespace
  without an external stage, local-only/partial/unknown ownership, and ambiguous
  physical layouts are refused.
- Exact **unfiltered** physical listing must contain only immediate accepted
  children and the directory ID backup, or the expected entry-wrapper members.
  A sidecar/reserved artifact is not ignored simply because a UI listing filters
  it. A duplicate or foreign name is not enrolled in the plan.
- `dir.c9r` is conditionally downloaded at its strong revision, size bounded,
  and matched to the actual directory ID (only trailing CR/LF is permitted on a
  legacy pointer). `dirid.c9r` is conditionally downloaded, cryptographically
  decrypted, and validated against the same ID. Long-name sidecars must match the
  exact canonical encrypted name, with a strong immutable revision.
- Accepted files retain an already known strong revision. No newer revision
  discovered during preparation becomes that accepted baseline. Metadata-only
  protocols must resolve an exact resource; native drivers may need to hash file
  bytes to prove it. A physical listing is performed again after sidecar reads
  to detect changed membership.
- For a directory the plan is: conditional backup unlink, safe empty content
  directory cleanup, conditional directory pointer unlink, optional shortened
  name sidecar unlink, safe empty entry wrapper cleanup. Paths are exact and
  collection cleanup stages are distinct, deterministic, outside the encrypted
  vault, anchored to the operation UUID.
- The plan is not a remote distributed transaction. The executor must confirm
  each retained immutable revision and nonrecursive empty collection
  cleanup, and preserve uncertainty or external additions. It may not infer
  global absence of aliases in unrelated, unaccepted subtrees.

## Performance and supported scope

This first implementation deliberately requires a full, settled, online
physical preflight **before local acceptance**, so it can block Finder deletion
for large directory trees. Two structural passes and small sidecar pinned reads
are needed; native adapters with no authoritative metadata hash can require
whole-file revision proof. Do not silently skip versions or use a filtered
cache to speed it up. Future asynchronous acceptance would need durable local
stable IDs and **already captured strong baselines**, visibility/ancestry
guards, and subsequent read-only reconciliation; a later revision must never
be substituted for an accepted original.

Legacy directories missing a valid encrypted backup or with alternate
noncanonical shortened layouts remain unaccepted rather than inferred deleted.
The separate settled snapshot executor tests do not themselves prove all
production protocol/parser behaviors.

## Targeted regression

`Tests/CloudDriveCoreTests/SettledDirectoryFormatProofRegression.swift` uses
the real Cryptomator format creation and upload code on disposable synthetic
storage nodes, including a normal root directory/file and shortened nested
directory/file. Production decryption of encrypted directory backups and
canonical path derivation are exercised. The writable setup is disabled before
proof preparation; no mutation is allowed during capture. It checks exact
immutable action paths, revisions, deterministic stages, Codable replay,
foreign and reserved members, malformed pointers, another directory's authentic
encrypted backup, corruption, missing/weak tag, wrong shortened name,
changed child revision, conflicting stage, stale/noncanonical/ROOT snapshot,
and legacy trailing CR/LF.

## v14 integrated result

The Debug runner completed both selectors with exit status 0:

```sh
scripts/test.sh --settled-directory-format-proof-only
CLOUDDRIVE_TEST_FILE_SLOT_TIMELINE=1 scripts/test.sh --settled-directory-snapshot-only
```

Format proof: 21 passing cases (13 exact physical actions in the successful
mixed short/long tree; all malformed/foreign/change cases rejected read-only).
Queue snapshot: all eight scenario groups passed, including proof rows and
action phases persisted before the first mutation. A foreign new member is
preserved along with the root directory's encrypted ID backup, with six
completed independent/known actions rather than seven. This is an isolated
format and queue result, not a deployment or production-server result.

## Exact predecessor extension (pending directory/file acceptance)

The additional bulk parameters `deferredObjectIDs` and
`directoryCreationReceipts` are intentionally separate. The first is an
exact set of captured pending owners whose predecessor has not confirmed.
Only their canonical expected physical names may be present or absent;
unknown members or type mismatches still fail closed. A deferred collection
may be absent only when it contains no required settled child. The bulk capture
returns **no action or adopted revision** for a deferred owner (including its
pointer, backup, and shortened sidecar); an all-deferred tree returns zero
actions, not a successful delete. Already settled sibling/child actions remain
frozen.

`captureDirectoryCreationPhysicalReceipt(name:parentDirectoryId:directoryId:)`
is an independent, read-only receipt preparation after the create operation.
It verifies the original actual directory UUID in the pinned pointer and
authenticated encrypted backup, the exact physical content address, and the
canonical shortened wrapper name and strong revision. It does not claim its
children are owned. Missing/weak/corrupt backup, wrong UUID, or unexpected
wrapper members cannot acknowledge the create. In particular the historical
best-effort backup upload can fail and leave a committed pointer: the receipt
must then remain unconfirmed rather than recreate a guessed identity.

The sync layer must bind each creation receipt to the same accepted
operation/generation/stable owner. When all pending predecessors are confirmed,
it passes their exact content revisions or directory creation receipts into a
full bulk capture; the directory's pointer/backup/name ETags must still match
the immutable receipt (even an equal-byte replacement with a different strong
validator is rejected). Any previously frozen physical actions must match
exactly, including stage paths, before missing actions may be persisted.

The format regression adds synthetic pending normal/shortened trees,
completely absent and partial wrappers, externally injected unknown members,
settled-child absence under deferred parent, zero actions when wholly
deferred, wrong/overlapping deferred owner sets, incorrect creation receipts,
and same-byte post-receipt revision changes. None of these tests use production
data or permit remote mutation during proof.

## Explicit backup recovery (creation worker only)

The strict receipt capture still performs *no writes*. A specific typed absence
is emitted only after an existing original UUID, the pinned strong directory
pointer, exact wrapper/name and content collection, and repeated authoritative
backup absence are all proved. The separate
`completeDirectoryCreationPhysicalReceipt(name:parentDirectoryId:directoryId:)`
may handle that typed case. It rechecks identical owner evidence, encrypts the
original UUID locally, rechecks identical evidence again, and publishes only
`dirid.c9r` in **create-if-absent** mode. A successful acknowledgement, a race,
or an ambiguous response each still require a strict read-only creation
receipt. A previously existing invalid backup is never overwritten; wrong or
changed pointer, unknown/foreign wrapper, inaccessible resource, or absent
content directory cannot authorize repair.

This recovery is not called by deletion proof preparation. It never recreates
a guessed directory ID, and it does not assert multi-request atomicity against
other clients. The final receipt checks the original strong pointer/name tags
again; unresolved outcomes remain pending. Repair-specific tests exercise a
single authentic conditional publication and repeat, a dropped response,
competing correct/incorrect backup, and all unknown or invalid prerequisites.

The retained v15-integrated (pending-inert) Debug runner passed the 21 settled
and 18 pending format-proof checks plus the eight durable queue scenario
groups. It predates the final repair-specific test addition; the repair group
must be rerun after the next coordinated compile.

The latest complete format module was independently compiled in a disposable
temporary build directory and executed with the actual Cryptomator synthetic
fixture: **51/51 passed** (21 settled + 18 pending + 12 creation backup repair).
The shared application/test build was not changed by this isolated harness.
The full worker/VFS integration still requires the coordinated product build
and its own namespace-acceptance scenarios.

## Pending MOVE path delta (gated admission only)

A projected root-deletion snapshot may exclude a directory or file already
accepted for MOVE out of that tree, or include an incoming item whose
predecessor has not yet published its final physical entry. The initial
read-only proof accepts an optional map of exact previously accepted
source/intermediate paths, keyed by accepted parent directory UUID. Each path
must be a direct canonical child of that parent's hashed content address; an
ordinary `.c9r` name must authenticate under that parent and round-trip to its
canonical path, and a shortened `.c9s` entry must be a canonical padded
URL-safe SHA-1 name and, if present, a collection. The reserved backup/pointer
and already-owned action paths are disallowed.

These members are optional, may be absent or present, and contribute zero
physical actions, zero newly discovered revisions and zero deletion ownership.
The proof never traverses their wrappers or payload. Any unlisted foreign
member still blocks acceptance. After all exact predecessor MOVE receipts are
durable, final proof capture must use an empty delta map and therefore reject
any old/intermediate entry still physically present. The ordinary final
snapshot membership and version conditions remain mandatory.

The independent actual-Format-8 regression extends the 51 earlier checks by
14 cases (65/65 total): outgoing shortened directory and ordinary file leave
their bytes and child hash tree intact and grant no deletion action; final
empty-map proof rejects old wrapper presence and succeeds after exact absence;
unknown/non-directory owner, nested path, reserved backup, collision with
accepted member, wrong-parent path, malformed or non-URL-safe shortened
digest, unauthentic ordinary name, incorrect shortened object type, and
foreign extra siblings all fail closed. This evidence uses synthetic storage
only; durable service predecessor/delta acceptance and real Finder integration
remain separate gates.
