# Managed directory pointer MOVE: gated Format 8 phase contract

This document describes the independent Format-layer implementation and synthetic evidence, not a claim that the Finder/service route or every real storage driver has passed its own integration gate.

## What moves

- The immutable plan derives the original and destination Cryptomator Format 8 paths from the accepted original directory UUID, original and destination names, and parent IDs.
- The original hashed data directory and encrypted `dirid.c9r` backup remain at the same address. Only the bounded `dir.c9r` pointer and, for a shortened entry, the encrypted `name.c9s` member are published to the new entry.
- No descendant payload is read, copied, rewritten, or removed. No new private metadata is introduced inside the vault.
- The existing external managed MOVE transaction namespace is reused for a source-scoped operation marker. Exact operation-specific content and a pinned strong tag are required; a marker owned by another operation is retained. Root vault configuration lacking a qualified external namespace fails closed.
- VFS must reject moving a directory beneath its own descendants before constructing a plan. Format validates canonical paths and original UUID, but does not traverse the logical tree to establish ancestry.

## Phase boundaries

1. Read-only plan: original version-pinned pointer, encrypted ID backup that decrypts to the original UUID, and optional name sidecar; target parent present and entry authoritatively absent.
2. Reserve the existing qualified external source marker. Persist its exact version.
3. Exclusive target wrapper creation. A present wrapper after an uncertain reply is not adopted; no generic recursive mkdir at the user entry.
4. Create the optional target encrypted name sidecar conditionally, and durably record its returned strong version.
5. Conditional create-only publication of the exact original raw pointer bytes, including bounded legacy trailing CR/LF when present. Acknowledged target version and strict target proof must be persisted before any source deletion. Equal UUID observed after an unknown PUT is not a substitute for the returned acknowledgement.
6. Verify the returned target pointer/name versions and original backup, then conditionally delete only the original source pointer. After an uncertain DELETE, prove absence read-only; if present, hold the operation rather than deleting again.
7. Remove original optional name sidecar on its original pinned strong version, then use the existing qualified empty-directory removal primitive. Unknown present collection or sidecar after an attempted delete is held; foreign members block cleanup.
8. Recheck target and source/stage absence before retiring the exact operation marker.

The durable caller must record the attempted/acknowledged phase and the separate target/name versions. Remote storage does not offer an atomic compare-and-swap across two distinct directory pointers; two pointers can transiently reference the same original UUID. The source-scoped marker protects cooperating CloudDrive operations, not arbitrary other writers. The original source is preserved for unknown target publication, and the target is protected before source removal. No unknown collection ownership is assumed from its shape alone.

## Fixed-object proof and performance

The MOVE proof intentionally does not enumerate members of the hashed content directory. It validates the exact wrapper shape, pointer and optional sidecar with bounded pinned reads, the fixed content collection address/type, and the encrypted original ID backup with a pinned GET and decryption proof. It then repeats exact checks of all proof-bearing objects. This differs from directory deletion, which must prove complete snapshot membership.

Synthetic in-memory driver, real Format 8 cryptographic operations, one nested directory and real encrypted sample file plus 1,000 opaque sibling objects for cross-parent cases:

| Case | Previous content listings | New content listings | Previous exact lookups / pinned reads | New exact lookups / pinned reads | Previous/New local elapsed |
|---|---:|---:|---:|---:|---:|
| short→short, same parent | 16 | 0 | 232 / 61 | 200 / 45 | 30 / 24 ms |
| short→long, cross-parent, 1,000 siblings | 16 | 0 | 266 / 72 | 234 / 56 | 136 / 50 ms |
| long→short, cross-parent, 1,000 siblings | 17 | 0 | 275 / 73 | 241 / 56 | 142 / 51 ms |
| long→long, same parent | 17 | 0 | 312 / 85 | 278 / 68 | 34 / 28 ms |

These times are local synthetic measurements, not network throughput/latency promises. S3 and WebDAV can use exact object metadata lookup (WebDAV Depth: 0). Some native filesystem drivers currently establish exact-object identity/absence via parent listing internally, so their physical metadata traffic may still grow with sibling count; the Format layer no longer requests direct child enumeration, and no descendant payload is downloaded. Optimizing driver-specific exact stat requires preserving the separate permission-vs-absence proof.

## Independent verification

`Tests/CloudDriveCoreTests/ManagedDirectoryPointerMoveFormatRegression.swift` exercises 16 cases against the exact physical synthetic storage and real Format 8 encryption:

- Ordinary/shortened four combinations, two cross-parent; unchanged original UUID, backup ciphertext/strong tag, child and nested content, and zero hashed content enumeration or child payload reads.
- Existing foreign wrapper; exclusive reserve race preserving foreign members; lost exclusive reply and repeated attempt not adopting the wrapper.
- Original backup same bytes but changed version, and corrupt encrypted backup claiming the old tag.
- Competing source-scoped marker retaining the original owner, while exact operation marker replay can be proven.
- Target PUT response loss and existing equal UUID not adopted; same UUID destination with newer version retains source.
- Source DELETE response loss reconciled through exact read-only absence and exactly one source DELETE.
- Foreign original wrapper child blocks cleanup and is retained.

Independent compilation of the changed Format module linked against the existing product modules and isolated fixture yielded 16/16 passes. Previous baseline was 12/12. No production vault, installation, or remote Git was used. The shared suite's selector is `--managed-directory-pointer-move-format-only` when registered by the integrated runner.

## Finder strict relocation admission (fixture preview)

The interactive MOVE policy is now strict read-only until the exact remote
receipt settles. The earlier relocation-only root experiment has been
superseded; even a cached relocation-only flag is treated as a hard lock.

- A selected file or directory root remains read-only until its individual
  MOVE settles. Descendants of a moving directory inherit the same protection;
  unrelated siblings and other vaults remain available.
- Prevent new writes, renames, deletions, child creation, move-in/out, and
  source/destination slot reuse. Admission checks the actual vault queue, WAL
  and namespace lease, not merely a Finder decoration or stale metadata.
- Retain early accepted dependency chains and immutable exact projections for
  recovery; no new interactive root relocation bypass is permitted. On
  confirmation, stable identity and directory UUID remain unchanged, old
  entrance is absent, only the directory pointer moves, and each item unlocks.
- The isolated regression covers eight sequential confirmed folder moves,
  four file moves, nested descendants, and independent mixed selection with
  one delayed member. The signed build 35 was tested in native Finder on a
  loopback WebDAV fixture, including actual delayed remote writes, lock
  indicators, per-item unlock, hashes and exact pointer inventory.

Preview admission still uses an explicit fixture UUID allowlist. This is not
a production-wide release; additional protocols and full regression must be
verified before broad enablement. Delete-specific behavior follows upstream;
only the shared admission MOVE guard remains local.
