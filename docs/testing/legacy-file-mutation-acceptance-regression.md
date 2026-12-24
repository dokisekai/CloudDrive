# Legacy file mutation acceptance: isolated regression

Run from the CloudDrive checkout:

```sh
CLOUDDRIVE_TEST_FILE_SLOT_TIMELINE=1 ./scripts/test.sh --online-browser-only
env -u CLOUDDRIVE_TEST_FILE_SLOT_TIMELINE ./scripts/test.sh --online-browser-only
```

This is a real SQLite legacy queue consumer and real Cryptomator-format
read/write test, with a disposable, filesystem-backed transport. It is not
an installed Finder UI test or a test against a real account. The test runner
owns the temporary shared directory. Only the synthetic key is shared with
the child process through a temporary, mode-0600 manifest removed at exit.

| Track | Initial state and operation | Evidence required |
| --- | --- | --- |
| Ordinary (flag independent) | Local source not yet admitted | No remote item |
| Ordinary | Durable unclaimed create then delete | No PUT, remote path absent |
| Ordinary | Durable unclaimed create then rename + cross-parent move | Same stable ID, old path absent, final decrypted bytes at new path |
| Ordinary | Explicitly excluded create | Local-only metadata; no remote bytes or queue row |
| Ordinary | Confirmed cloud-only, hydrated, clean replace, clean move/delete | Download and final edit byte checks, retained identity after MOVE and actual presence/absence |
| Experimental | Claimed PUT A then replace A and delete A; create B, replace B, delete B; recreate C | Separate object and stable identities, old owners not visible, independent D completes; A really commits before its response is lost |
| Experimental | Cold consumer process starts with no delivered revision | Original A claim and stable ID retained without duplicate PUT; C not released |
| Experimental | Same cold process obtains pinned exact byte proof | Original A not uploaded again; decrypt A replacement, B initial, B replacement and C in order; C stable ID and final bytes |
| Experimental | Managed MOVE while awaiting dispatch, then modify | No premature cloud claim, exact destination content, original absent, stable identity |
| Experimental | Second managed MOVE, then delete before dispatch | Exact owner hidden locally at acceptance; both remote paths absent after worker confirmation |

Use the test exit status together with the `LEGACY ORDINARY PASS` and
`LEGACY SLOT CHILD PASS` markers. Neither planned assertions nor a compile-only
result constitute passing evidence. With the flag disabled the experimental
branches do not run. Real protocol-specific behavior and Finder UI remain
separate acceptance gates.

## Local failures and independently encrypted copy

The ordinary branch also uses the Finder staging helper directly and injects
typed `ENOSPC`/`EACCES` at existing journal checkpoints and immediately before
its first write. It never fills the host disk or changes host permissions.
Before admission it expects no destination metadata, queue or visible owner.
After admission it expects the exact accepted bytes to remain recoverable.
Cancellation tests distinguish these boundaries and never treat a canceled,
unpublished staging copy as cloud data.

The collision fixture checks composed/decomposed and case-equivalent names in
the same local admission lane, then separately starts a physical second-client
conditional-create race. The remote winner must retain the same revision,
ciphertext and decrypted bytes; the losing payload must remain recoverable.

The cross-vault fixture exercises normal hydrate → destination acceptance
rather than claiming a native cross-vault move or remote COPY. Two independent
fixture vaults use different keys and endpoint roots and have the same
filename. The destination can decrypt its ciphertext; the source key cannot.
The target-only ignore rule must create a local-only item with no remote copy.
Finder's real cross-domain gesture and third-party protocol handling remain
separate gates.
