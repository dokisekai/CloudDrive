#!/usr/bin/env python3
"""Prepare one disposable fixture; verify native Finder copy/move/delete and cold read.
Only prepare creates new synthetic data. GUI steps are performed by macOS Finder;
verification is read-only except ordinary materialization by a content read.
Never retries a mutation and never accesses a non-CD-Live domain.
"""
import argparse
import hashlib
import importlib.util
import json
from pathlib import Path
from collections import Counter

spec = importlib.util.spec_from_file_location("mounted_matrix", Path(__file__).with_name("run-finder-operation-matrix.py"))
runner = importlib.util.module_from_spec(spec)
spec.loader.exec_module(runner)
op = runner.op
matrix = op.matrix
PHASES = ("baseline", "copied", "moved", "deleted", "evicted", "cold-read")
LEAVES = {"a.bin": 65537, "Tree/Nested/leaf.bin": 131089}
CHILD_DIRS = {"Tree", "Tree/Nested", "Tree/Nested/Empty"}
BOXES = {"Origin", "CopyBox", "MoveBox"}


def manifest(mount, domain, run):
    return {"mount": mount, "domain": domain.upper(), "run": run,
            "files": {rel: {"size": size, "sha256": hashlib.sha256(payload(run, rel)).hexdigest()}
                      for rel, size in LEAVES.items()}}


def payload(run, rel):
    return hashlib.shake_256((run + "/" + rel).encode()).digest(LEAVES[rel])


def expected(m, phase):
    dirs = set(BOXES)
    files = {}
    boxes = {"Origin"} if phase == "baseline" else ({"Origin", "CopyBox"} if phase == "copied" else
             ({"MoveBox", "CopyBox"} if phase == "moved" else {"MoveBox"}))
    for box in boxes:
        dirs.update(f"{box}/{d}" for d in CHILD_DIRS)
        files.update({f"{box}/{r}": v for r, v in m["files"].items()})
    return files, dirs


def write_json(path, data):
    with path.open("x", encoding="utf-8") as stream:
        json.dump(data, stream, ensure_ascii=False, indent=2)


def delta(previous, current):
    old, new = previous["objects"], current["objects"]
    return set(old)-set(new), set(new)-set(old), {k for k in old.keys() & new.keys() if old[k] != new[k]}


def transition_errors(phase, m, prior, states, inventory):
    """Pure proof validator, also exercised by unit regressions."""
    errors = []
    fs, ds = expected(m, phase)
    if set(states) != set(fs) | ds | {""} or not all(matrix.confirmed(s) for s in states.values()):
        return ["Incomplete or unconfirmed current identity evidence"]
    if phase == "baseline":
        if prior.get("manifest") != m or prior.get("phase") != "prepare":
            return ["Unverified prepare inventory"]
    else:
        preceding = PHASES[PHASES.index(phase)-1]
        if prior.get("manifest") != m or prior.get("phase") != preceding or not prior.get("passed"):
            return ["Successful preceding phase required"]
        old_fs, old_ds = expected(m, preceding)
        previous_states = prior.get("states", {})
        if (set(previous_states) != set(old_fs) | old_ds | {""}
                or not all(matrix.confirmed(s) for s in previous_states.values())):
            return ["Incomplete or unconfirmed preceding identity evidence"]
        previous_ids = {matrix.stable_id(s) for s in previous_states.values()}
        if len(previous_ids) != len(previous_states):
            return ["Duplicate preceding identity evidence"]
        for rel, state in states.items():
            previous = rel
            if phase == "moved" and rel.startswith("MoveBox/"):
                previous = "Origin/" + rel.removeprefix("MoveBox/")
            if phase == "copied" and rel.startswith("CopyBox/"):
                if matrix.stable_id(state) in previous_ids:
                    errors.append("Copy reused prior identity: " + rel)
            elif previous not in prior["states"] or matrix.stable_id(state) != matrix.stable_id(prior["states"][previous]):
                errors.append("Identity changed: " + rel)
    if len({matrix.stable_id(s) for s in states.values()}) != len(states):
        errors.append("Duplicate stable identity")
    removed, added, modified = delta(prior["inventory"], inventory)
    expected_delta = {
        "baseline": (0, 2*(1+len(BOXES)+len(CHILD_DIRS))+len(LEAVES)),
        "copied": (0, 2*len(CHILD_DIRS)+len(LEAVES)),
        "moved": (2, 2), "deleted": (2*len(CHILD_DIRS)+len(LEAVES), 0),
        "evicted": (0, 0), "cold-read": (0, 0),
    }[phase]
    if (len(removed), len(added)) != expected_delta or modified:
        errors.append({"unexpected physical delta": {"removed": sorted(removed), "added": sorted(added), "modified": sorted(modified)}})
    if phase == "moved" and Counter(prior["inventory"]["objects"][x]["sha256"] for x in removed) != Counter(inventory["objects"][x]["sha256"] for x in added):
        errors.append("Moved ciphertext bytes changed")
    if inventory.get("duplicateDirectoryPointers"):
        errors.append("Duplicate encrypted directory pointer")
    return errors


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("phase", choices=("prepare", *PHASES))
    p.add_argument("--mount", required=True)
    p.add_argument("--domain-id", required=True)
    p.add_argument("--run", required=True)
    p.add_argument("--evidence-dir", required=True, type=Path)
    source = p.add_mutually_exclusive_group(required=True)
    source.add_argument("--cipher-root", type=Path)
    source.add_argument("--container")
    p.add_argument("--allow-write", action="store_true")
    a = p.parse_args()
    root = op.safe_mount(a.mount, a.domain_id, a.run)
    evidence = a.evidence_dir.resolve()
    cloud = (Path.home()/"Library/CloudStorage").resolve()
    if cloud == evidence or cloud in evidence.parents:
        p.error("Refuse evidence in cloud storage")
    if a.cipher_root and (a.cipher_root.resolve() == evidence or a.cipher_root.resolve() in evidence.parents):
        p.error("Evidence may not overlap the ciphertext root")
    m = manifest(a.mount, a.domain_id, a.run)
    if a.phase == "prepare":
        if not a.allow_write or evidence.exists() or root.exists() or root.is_symlink():
            p.error("Explicit write authorization and a new fixture/evidence path required")
        evidence.mkdir(parents=True)
        (evidence/"prepare").mkdir()
        inv = runner.physical_snapshot(a, evidence/"prepare"/a.mount.removeprefix("CloudDrive-"))
        write_json(evidence/"prepare.json", {"manifest": m, "phase": "prepare", "inventory": inv})
        root.mkdir()
        for box in sorted(BOXES):
            (root/box).mkdir()
        for rel in sorted(CHILD_DIRS, key=lambda s: len(s.split("/"))):
            (root/"Origin"/rel).mkdir()
        for rel in LEAVES:
            with (root/"Origin"/rel).open("xb") as f:
                f.write(payload(a.run, rel))
        print("Prepared independent synthetic GUI sample", root)
        return
    # No second write to accepted proof files. Failed observations are retained
    # with unique attempt suffixes, and do not authorize any future mutation.
    if (evidence/(a.phase+".json")).exists() or not root.is_dir() or root.is_symlink():
        p.error("Refuse already accepted proof or unavailable fixture")
    index = PHASES.index(a.phase)
    prior = json.loads((evidence/(("prepare" if index == 0 else PHASES[index-1])+".json")).read_text())
    if prior.get("manifest") != m or (index > 0 and not prior.get("passed")):
        p.error("Wrong or unverified prior evidence")
    attempt = 1
    while (evidence/f"{a.phase}-attempt-{attempt:03d}").exists():
        attempt += 1
    trial = evidence/f"{a.phase}-attempt-{attempt:03d}"
    trial.mkdir()
    inv = runner.physical_snapshot(a, trial/a.mount.removeprefix("CloudDrive-"))
    fs, ds = expected(m, a.phase)
    actual = {str(x.relative_to(root)) for x in root.rglob("*") if x.name != ".DS_Store"}
    errors = []
    states = {}
    hashes = {}
    if actual != set(fs)|ds:
        errors.append({"missing": sorted((set(fs)|ds)-actual), "unexpected": sorted(actual-(set(fs)|ds))})
    for rel in sorted(set(fs)|ds|{""}):
        try:
            path = matrix.checked_path(root, rel) if rel else root
            state = matrix.diag.evaluate(path)
            states[rel] = state
            if not matrix.confirmed(state):
                raise ValueError("Item not confirmed")
            if rel in fs:
                if not path.is_file() or path.stat().st_size != fs[rel]["size"]:
                    raise ValueError("Size or type changed")
                blocks = path.stat().st_blocks
                if rel == "MoveBox/a.bin" and a.phase == "evicted":
                    if blocks != 0:
                        raise ValueError("Native Remove Download did not evict allocation")
                    continue
                if rel == "MoveBox/a.bin" and a.phase == "cold-read" and blocks == 0:
                    raise ValueError("Download Now not yet materialized; no hash read performed")
                hashes[rel] = matrix.digest(path)
                if hashes[rel] != fs[rel]["sha256"]:
                    raise ValueError("Content hash changed")
            elif not path.is_dir():
                raise ValueError("Expected directory")
        except (OSError, ValueError, RuntimeError) as exc:
            errors.append({"path": rel, "error": str(exc)})
    if not errors:
        errors += transition_errors(a.phase, m, prior, states, inv)
    result = {"manifest": m, "phase": a.phase, "passed": not errors, "states": states, "hashes": hashes,
              "inventory": inv, "expectedFiles": fs, "expectedDirectories": sorted(ds), "errors": errors}
    write_json(trial/"result.json", result)
    if errors:
        print(json.dumps(errors, ensure_ascii=False))
        raise SystemExit(1)
    write_json(evidence/(a.phase+".json"), result)
    print("PASS native smoke evidence", a.mount, a.phase, "files", len(fs), "dirs", len(ds))


if __name__ == "__main__":
    main()
