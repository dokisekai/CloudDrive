#!/usr/bin/env python3
"""Verify actual Finder offline move/undo capture without changing any files.

Requires a disposable isolated WebDAV fixture; the snapshots must come from
actual Finder operations and confirmed isolation. The verifier cannot establish
that the network was offline: retain the fault injector log separately.
"""
import argparse
import importlib.util
from pathlib import Path

spec = importlib.util.spec_from_file_location(
    "finder_trash_matrix", Path(__file__).with_name("verify-finder-trash-matrix.py")
)
matrix = importlib.util.module_from_spec(spec)
spec.loader.exec_module(matrix)

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("evidence", type=Path)
parser.add_argument("--through", choices=["undo", "purge"], default="purge")
args = parser.parse_args()
read = lambda name: matrix.load(args.evidence, name)
check = matrix.check
baseline, upload, offline_move, trash, offline_restore, undo = (
    read(name) for name in (
        "baseline.json", "upload.json", "during-offline.json", "after-reconnect.json",
        "during-offline-undo.json", "after-undo-reconnect.json"
    )
)
for name, snapshot in zip(
    ("baseline", "upload", "offline move", "reconnect", "offline undo", "undo"),
    (baseline, upload, offline_move, trash, offline_restore, undo),
):
    check(not snapshot.get("duplicateDirectoryPointers"), f"{name}: duplicate directory IDs")
b, u, o, t, r, a = (d["objects"] for d in (baseline, upload, offline_move, trash, offline_restore, undo))
check(all(u.get(k) == v for k, v in b.items()) and len(u) == len(b) + 1,
      "sample upload must add exactly one object")
check(u == o, "offline move must keep original uploaded ciphertext until reconnect")
removed, added = set(u) - set(t), set(t) - set(u)
check(len(removed) == 1 and len(added) == 2, "expected exactly one moved entry and one recovery record")
check(all(t[k] == u[k] for k in set(u) & set(t)), "existing ciphertext modified")
check(all(t.get(k) == v for k, v in b.items()), "baseline ciphertext changed")
check(u[next(iter(removed))] in [t[k] for k in added], "source ciphertext not preserved")
check(t == r, "offline undo must preserve recovery payload and record until reconnect")
check(u == a, "reconnected Undo must restore exact upload inventory")
before, after_trash, after_undo = (read(n) for n in ("before-states.json", "trash-states.json", "undo-states.json"))
check(len(before) == 1, "expected one explicit synthetic sample")
matrix.compare(before, after_trash, "trash")
matrix.compare(before, after_undo, "undo")
if args.through == "purge":
    purge = read("purge-final.json")
    check(not purge.get("duplicateDirectoryPointers") and purge["objects"] == b, "cleanup changed baseline")
    print(f"PASS: offline move & undo, identity and residency unchanged; final {len(b)} ciphertexts preserved")
else:
    print("PASS through Undo (purge NOT checked): offline move & undo; identity, residency, and ciphertext preserved")
