# Settled directory deletion — isolated acceptance fixture

The fixture targets immutable, fully known, settled encrypted directory trees.
It does not claim that a cache-only or partially listed tree is a complete remote
snapshot, or that pending child mutations can be cancelled safely.

Test: `Tests/CloudDriveCoreTests/SettledDirectorySnapshotRegression.swift`  
Entry: `runSettledDirectorySnapshotRegression()`  
Requires the test-only `CLOUDDRIVE_TEST_FILE_SLOT_TIMELINE=1` gate. Run the scoped test in the isolated test runner:

```sh
CLOUDDRIVE_TEST_FILE_SLOT_TIMELINE=1 scripts/test.sh --settled-directory-snapshot-only
```

## Isolation and evidence

The fixture creates unique temporary directories with physical synthetic file
bodies and isolated metadata/queue SQLite databases. The storage test double
computes SHA-256 on its actual on-disk bytes before each conditional member
deletion, and uses native nonrecursive `rmdir` for collections; a legacy
recursive or unconditioned deletion call throws. It never connects to a real
server or reads an existing vault. The VFS stub supplies pre-admission
exact identities and frozen proofs, and only hides/retires those stable
owners with the matching acceptance token.

The ordinary tree is a root directory plus one file and one nested directory
with its own file. For each directory the four physical steps are the pinned
`dirid.c9r`, empty content directory, pinned `dir.c9r`, and empty wrapper.
The test observes every mutation and physical file/collection at the storage
boundary; queue and metadata use production service/SQLite code.

| Case | Expected safety invariant |
|---|---|
| Normal | Exact local owners are hidden before any remote mutations; deepest child precedes root, all physical actions occur once, exact owners retire. |
| Member commit then lost response | Reopen sees accepted member absent; remaining steps complete without reissuing that member. |
| Member unknown (no commit) | Reopen retains the member and pending root; no speculative retry of attempted member. |
| Collection commit then lost response | Reopen verifies absence and finishes remaining actions, no repeated rmdir. |
| Foreign post-acceptance member | Foreign bytes remain exactly intact; root cannot be retired from incomplete proof. |
| Changed child revision | New bytes survive; no mutation adopts a fresh revision as if it belonged to the accepted old child. |
| Independent branch mixed with unknown branch | Independent accepted tree drains; unresolved branch and its old member remain retained. |
| Invalid plan | Incomplete, duplicate, outside-parent and omitted-child snapshots create neither local hide nor queue/network mutation. |

Every successful case also repeats acceptance before consumption and reopens
the worker after successful receipt, checking mutation counts. Retry clocks
may be advanced inside the isolated fixture; proof rows and failure state are
not altered.

This is a production service/SQLite test with a local format-aware fixture,
not a live Cryptomator/File Provider or six-protocol acceptance result.

## First v13 scoped run

The Debug runner passed all eight scenario groups. Physical mutations:
normal 10; member response lost after commit 10; member unknown 1;
collection response lost after commit 10; external addition 7; changed
child 5; unknown branch with independent branch 11; invalid snapshots 0.
For confirmed actions, those counts were unchanged on a further reopen.
The durable plan and per-action phases were independently checked in SQLite.
This first run predates any subsequent tightening of production physical
proof shape; rerun the selector with each updated build.
