# Pending directory mutations: VFS admission/projection contract (proposed)

This is the extension after the settled-directory gate. A completed
settled-only test is not evidence that this extension exists.

## Accepted capture

Take the current root/version, its exact VFS stable ID and parent/name under
the subtree's existing exclusive admission lease, and capture independently
from the durable VFS and sync graph:

- Exact visible tree after approved local moves, including object ID, stable
  ID, parent ID, clear name, canonical entry path and hashed content address
  for directories. Keep the prior owned presentation for each unresolved move.
- For an unchanged proven child, preserve the approved strong revision and
  accepted path. For any unconfirmed child, identify the single latest
  authoritative operation ID, generation ID, stable owner, accepted original
  source and destination, and immutable payload proof. Record every needed
  predecessor/edge, not a metadata-status string or whichever queue row sorts
  first.
- A queued create is not evidence that the remote path is absent. A claimed
  create or PUT with a lost response remains represented, and its exact
  accepted bytes/conditional receipt must be resolved first. A confirmed
  local-only child has no remote delete authority; a local-only edit with an
  uncertain remote counterpart remains unqualified.
- Capture physical memberships in two forms: exact known resources at the
  moment of admission and specific path deltas promised by approved operations.
  Later reads may verify those deltas against their exact receipts and assert
  the remaining set. They cannot add unknown members to the deletion plan.

Reject unlinked WAL/legacy operations, unresolved roots, alias/stable-ID drift,
cyclic ancestry, external members and any unqualified version. Record an
actionable pending/unqualified result; never downgrade to recursive deletion
or cancel an unrelated child merely to obtain a clean tree.

## Moves that cross the boundary

The projected tree contains the post-admission parent/name, not the inferred
location of bytes. A child moved **out** before root delete remains in its
new tree. The old subtree plan waits for the exact source-out MOVE receipt and
proves old source absence; it must not delete the destination. A child moved
**in** before root delete belongs to the accepted final subtree. Its delete is
gated on the exact destination receipt, and never deletes its old independent
source. For a move wholly inside the deleting tree, accept one stable member
with prior/source and final/destination paths; do not include two logical
owners. A moving directory also carries its independent hashed content address
and all known descendant IDs. A moving root or parent receives the same
predecessor treatment or is conservatively rejected until implemented.

## Local projection and same-name replacement

Use a unique root-delete token for the whole immutable accepted tree. Hide the
old projected root and its accepted owned descendants only after the journal.
Do not retire their ID rows, mappings or generation bytes until exact remote
receipts and final physical absence ratify that token. Old callbacks and late
listing merge must use the token/captured owner, never the currently visible
child matching the name. Outgoing owners are not hidden with the old root.
An historical source-path reservation is protective only; it grants no
deletion authority for a new owner.

A new root at the same canonical path gets a new Cryptomator directory UUID,
new Finder stable ID and independent hashed storage. Reserve the normalized
parent/name slot under the active old-delete token while both local records
remain separately addressable. Its local children can durably enqueue under
this new UUID, but no new pointer PUT or child transfer can pass the old root
barrier. Once the old exact receipt proves absence, use create-only publication
of the new pointer; an existing foreign pointer or 412 is conflict, not
adoption. An ambiguous new mkdir may be recovered only by an exact verified
pointer to its original accepted UUID. Delete A → create B → delete B → create C
requires a separate sequence edge for every transition.

The rejection-only settled gate deliberately cannot reserve a new same-name
root before proving the old pointer absent. Do not reuse that restriction as
evidence that this reservation/projection extension is complete.

## Fixture gates

1. Accept a root with an unclaimed child, a separately claimed/committed-lost
   child PUT and a replaced immutable child. Check the root acknowledgement
   remains pending before any remote delete, exact timestamps/edges survive
   reconnect, no original PUT doubles, and a disjoint tree can finish.
2. Hold MOVE out and MOVE in at separate steps; assert the old source absence,
   moved-out retained target bytes, moved-in conditional delete and correct
   bytes under any unrelated same-name destination.
3. Queue a new same-name root and a child while old root proof is pending.
   Record stable IDs and directory UUIDs on both timelines, restore through
   a new process, and independently verify the new pointer, child plaintext,
   old children/physical addresses absent and old receipt unable to affect the
   new owner.
4. Inject mismatched receipt ETag, external unrecorded child, late stale
   Finder/online listing and journal interruption at each visibility boundary.
   Check the proposed state remains pending or fails closed and no new path
   is surrendered to the old token.

### Worker permission boundary

A tree marked pending-delete normally blocks any upload that traverses it.
The only exception is an exact permit produced by the durable queue authority.
It must bind the original delete snapshot + token, delete operation, particular
predecessor operation/generation, stable item/object IDs, and accepted target.
The provider may traverse only ancestor IDs computed from that validated
snapshot, and only for the authorized create/save/mkdir. Queue authority also
orders ancestor mkdir confirmation before a child's transfer. Unrelated tasks,
general MOVE and fallback legacy actions receive no permission to traverse the
hidden namespace. A permitted create/replace must not publish this hidden
old owner back into normal enumeration.

## Implemented first slice and observed fixture evidence

The opt-in actual legacy consumer now covers claimed file PUT, queued nested
mkdir and accepted child files in the old root while a same-name replacement
root and its child are accepted before the old receipt. The local directory
lane and exact hidden ancestor permits are enabled only for typed accepted
intents. The observed v16 `--online-browser-only` fixture passed:
- Old remote pointer remained while only the new root was locally visible.
- New root retained its own UUID/stable ID through exact retry, then published
  exactly that UUID in its verified pointer.
- All old independent paths disappeared; the new child decrypted from a fresh
  remote read to the expected plaintext.
- The settled recursive and stale/nonrecursive controls passed alongside the
  existing separate-process file response-loss test; default-OFF run did not
  enter either experimental fixture.

The pending directory workflow above was exercised in one process, not across
a directory-process restart or an installed Finder gesture. The independent
file-slot restart test does not substitute for a directory restart. Pending
MOVE-in/out and moving-ancestor projection remain outside this first slice
and must stay safely unqualified until implemented and verified.

## Folder MOVE and pending tree-delta acceptance

Test-only opt-in:

```sh
CLOUDDRIVE_TEST_FILE_SLOT_TIMELINE=1 CLOUDDRIVE_TEST_DIRECTORY_MOVE=1 \
  CLOUDDRIVE_TEST_DIRECTORY_MOVE_DELTA=1 ./scripts/test.sh --online-browser-only
```

The actual v21 queue/VFS/filesystem fixture passed both
`LEGACY DIRECTORY MOVE PASS` and `LEGACY DIRECTORY MOVE DELTA PASS`.
The test separates an overlapping local foreground lease (must reject) from
a genuinely claimed child PUT on the remote worker lane (its exact local
folder MOVE must be accepted, but the remote pointer must wait). A delayed
remote listing must not restore the projected old icon or mark the remote
destination complete. It also verifies the earlier nested edit and later
child queue edges, preserves independent mixed-selection files, and verifies
same-name old MOVE-out reuse with a different accepted UUID and a queued
A→B→A sequence with the same original UUID.

The delta fixture checks actual target/stable identity and decrypted
payload after a move out of a parent that is immediately selected for deletion.
The move-out's old physical entry is permitted only as a bounded known delta,
never as a delete target. For a move into a parent selected for deletion, the
exact destination receipt precedes deletion of that selected received subtree.
After these operations the independent outside bytes still decrypt correctly.

These are isolated filesystem transport and real legacy worker assertions.
They are not live Finder interactions, per-protocol end-to-end acceptance,
or a complete directory process-kill/restart matrix. The independent file
cold-process fixture remains separately verified. The new admissions stay
disabled in released builds.

### Exact independently hidden owners (v23)

The VFS enumerates raw subtree ownership under the local admission lease, then
separates the visible captured entries from independently accepted deletes.
Each excluded row must match the previous journal owner and retained local
tombstone. A same-path replacement has its own ID and stable identity and
remains a visible member of the new snapshot. A previous owner's path can
only be used to explain initial physical membership; it must not become a
second unlink by the new root. Exact prior retirement and final fresh physical
proof precede the new recursive delete. Local retirement still requires the
exact visible snapshot (no unknown or independently unretired rows).
The Finder/App overlapping file-delete bridge now uses the active encrypted
provider's exact sync manager rather than a separately looked-up manager.

Isolated v23 build6 all-ON `--online-browser-only` ran with
`CLOUDDRIVE_TEST_DIRECTORY_EXCLUDED_OWNER=1` in addition to the three existing
timeline/MOVE/delta switches. The legacy consumer test observed A genuinely
claimed, the exact A delete and A slot absence before B's first PUT, and the
first B plaintext immediately before its immutable replacement. A separately
deleted nested subtree and its new same-name directory and child were included;
two selected roots converged independently while the unselected D still
decrypted to its original bytes. The same binary passed the suite with all
four opt-ins unset. This is a filesystem-backed integration result, not
installed Finder UI, directory process-restart, or third-party protocol
acceptance.
