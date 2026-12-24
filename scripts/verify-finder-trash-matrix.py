#!/usr/bin/env python3
"""Verify read-only evidence captured during a native Finder Trash matrix.

This does not automate Finder, open or download files, or change a vault.
Evidence comes from actual Finder actions plus fileproviderctl/stat and
inspect-cryptomator-fixture.py against a disposable CD-Live fixture.
See docs/testing/finder-trash-regression.md for the required capture format.
"""
import argparse
import collections
import json
from pathlib import Path


def check(condition, message):
    if not condition:
        raise AssertionError(message)


def load(directory, name):
    data = json.loads((directory / name).read_text())
    check(isinstance(data, dict), f"{name}: expected a JSON object")
    return data


def compare(before, after, phase):
    check(set(before) == set(after), f"{phase}: missing or extra item IDs")
    for path, b in before.items():
        a = after[path]
        check(b["stable"] == a["id"], f"{phase}: stable ID changed: {path}")
        check(b["uploaded"] == a["upload"] == "1", f"{phase}: upload not settled: {path}")
        check(b["downloaded"] == a["download"], f"{phase}: materialization changed: {path}")
        check("uchg" not in a["stat"], f"{phase}: stale lock: {path}")
        check("w" in a["stat"].split()[0][1:4], f"{phase}: user not writable: {path}")
        if phase == "trash" and "/" not in path:
            check(a["parent"] == "NSFileProviderTrashContainerItemIdentifier", f"{phase}: wrong Trash parent: {path}")
        else:
            check(a["parent"] == b["parent"], f"{phase}: parent changed: {path}")
        if not b["stat"].startswith("d"):
            blocks = int(a["stat"].split()[-1])
            if b["downloaded"] == "0":
                check(blocks == 0 and "dataless" in a["stat"], f"{phase}: cloud-only payload hydrated: {path}")
            else:
                check(blocks > 0 and "dataless" not in a["stat"], f"{phase}: downloaded payload evicted: {path}")


def verify(directory, roots, entries, through='purge'):
    baseline = load(directory, "matrix-baseline.json")
    upload = load(directory, "matrix-upload.json")
    trash = load(directory, "matrix-trash.json")
    undo = load(directory, "matrix-undo.json")
    purge = load(directory, "matrix-purge-final.json") if through == "purge" else None
    before = load(directory, "matrix-before-states-final.json")
    during = load(directory, "matrix-trash-states.json")
    after = load(directory, "matrix-undo-states.json")
    check(len(before) == entries, "unexpected test entry count")
    check(sum("/" not in r for r in before) == roots, "unexpected matrix root count")
    check(len({v["stable"] for v in before.values()}) == entries, "non-unique item identity")
    compare(before, during, "trash")
    compare(before, after, "undo")
    for name, doc in [("baseline", baseline), ("upload", upload), ("trash", trash), ("undo", undo), ("purge", purge)]:
        if doc is not None:
            check(not doc.get("duplicateDirectoryPointers"), f"{name}: duplicate Cryptomator directory IDs")
    b, u, t, a = (s["objects"] for s in (baseline, upload, trash, undo))
    check(all(u.get(k) == v for k, v in b.items()), "original vault modified during upload")
    check(all(t.get(k) == v for k, v in b.items()), "original vault modified during Trash move")
    removed = set(u) - set(t)
    added = set(t) - set(u)
    check(len(removed) == roots, "Trash move changed wrong number of top-level entries")
    check(len(added) == 2 * roots, "expected exact moved entries plus one record per item")
    check(all(t[k] == u[k] for k in set(u) & set(t)), "existing ciphertext modified during Trash move")
    removed_hashes = collections.Counter((u[k]["size"], u[k]["sha256"]) for k in removed)
    added_hashes = collections.Counter((t[k]["size"], t[k]["sha256"]) for k in added)
    check(not (removed_hashes - added_hashes), "original entry ciphertext missing from Trash")
    check(a == u, "Undo must return exact original ciphertext inventory")
    if purge is not None:
        check(purge["objects"] == b, "permanent deletion must return exact pre-test inventory")
        print(f"PASS: {roots} roots, {entries} identities/states, {len(u)} restored ciphertexts, {len(b)} unchanged after final purge")
    else:
        print(f"PASS through Undo (purge NOT checked): {roots} roots, {entries} identities/states, {len(u)} restored ciphertexts")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("evidence", type=Path)
    parser.add_argument("--roots", type=int, default=7)
    parser.add_argument("--entries", type=int, default=27)
    parser.add_argument("--through", choices=["undo", "purge"], default="purge", help="Optional non-destructive checkpoint; default validates final purge too")
    args = parser.parse_args()
    verify(args.evidence, args.roots, args.entries, args.through)
