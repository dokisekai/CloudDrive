#!/usr/bin/env python3
"""Explicit isolated File Provider fixtures; prepare writes new samples only.
Verification never renames or deletes data. Reading content may materialize it.
"""
import argparse
import hashlib
import importlib.util
import json
import pathlib
import re
import sys

spec = importlib.util.spec_from_file_location("fpdiag", pathlib.Path(__file__).with_name("diagnose-fileprovider-item.py"))
diag = importlib.util.module_from_spec(spec)
spec.loader.exec_module(diag)
PROTOCOLS = {"WebDAV", "S3", "FTP", "SMB", "NFS", "FTPS"}
GROUPS = {"files": ["a.bin", "b.bin", "c.bin"], "directories": ["a/root.bin", "a/one/two/deep.bin", "b/root.bin", "b/one/two/deep.bin", "c/root.bin", "c/one/two/deep.bin"], "mixed": ["a.bin", "b/root.bin", "b/one/two/deep.bin", "c.bin"]}
# "target/" is in the default ignore list. These explicit fixture names
# avoid it; the verifier also rejects actual exclusion decorations.
DEST = "matrix-destination"


def digest(path):
    h = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            h.update(block)
    return h.hexdigest()


def root_for(protocol, run):
    if protocol not in PROTOCOLS or not re.fullmatch(r"CD-matrix-[A-Za-z0-9-]{1,80}", run):
        raise ValueError("Explicit isolated CD-Live protocol and CD-matrix-* name required")
    return pathlib.Path.home() / "Library/CloudStorage" / ("CloudDrive-CD-Live-" + protocol) / run


def expected_manifest(protocol, run):
    expected = {}
    for group, files in GROUPS.items():
        for rel in files:
            src = f"{group}/source/{rel}"
            n = 50000 + len(expected) * 509
            data = hashlib.shake_256(src.encode()).digest(n)
            expected[src] = {"sha256": hashlib.sha256(data).hexdigest(), "size": n}
    return {"version": 2, "protocol": protocol, "run": run, "destination": DEST, "files": expected}


def checked_path(root, rel):
    p = pathlib.PurePosixPath(rel)
    if p.is_absolute() or not p.parts or ".." in p.parts:
        raise ValueError("Unsafe fixture path")
    if root.parent.is_symlink() or root.is_symlink():
        raise ValueError("Unexpected fixture symlink")
    for i in range(1, len(p.parts) + 1):
        if (root / pathlib.Path(*p.parts[:i])).is_symlink():
            raise ValueError("Unexpected fixture symlink")
    return root / p


def prepare(root, manifest, data):
    if not root.parent.is_dir() or root.parent.is_symlink():
        raise ValueError("Explicit isolated test domain required")
    if root.exists() or root.is_symlink() or manifest.exists() or manifest.is_symlink():
        raise FileExistsError("Refusing to alter an existing test fixture or manifest")
    root.mkdir()
    for group in GROUPS:
        (root / group / DEST).mkdir(parents=True)
    for src, info in data["files"].items():
        p = checked_path(root, src)
        p.parent.mkdir(parents=True, exist_ok=True)
        with p.open("xb") as f:
            f.write(hashlib.shake_256(src.encode()).digest(info["size"]))
    with manifest.open("x") as f:
        json.dump(data, f, indent=2)


def load_manifest(path, protocol, run):
    expected = expected_manifest(protocol, run)
    if json.loads(path.read_text()) != expected:
        raise ValueError("Invalid or legacy fixture manifest; use a fresh v2 fixture (never rewrite old data)")
    return expected


def directory_paths(files):
    return sorted({str(p) for src in files for p in pathlib.PurePosixPath(src).parents
                   if len(p.parts) >= 3})


def destination(src, mode):
    group, _, *tail = pathlib.PurePosixPath(src).parts
    if mode == "rename":
        return str(pathlib.PurePosixPath(group, "source", "renamed-" + tail[0], *tail[1:]))
    return str(pathlib.PurePosixPath(group, DEST, *tail))


def stable_id(state):
    return str(state.get("itemIdentifier") or "").strip('"')


def confirmed(state):
    return (state.get("confirmed") is True and not state.get("excludedDecoration")
            and state.get("isExcludedFromSync") is not True and bool(stable_id(state))
            and not state.get("uploadingError") and not state.get("downloadingError"))


def read_baseline(path, manifest):
    evidence = json.loads(path.read_text())
    originals = set(manifest["files"]) | set(directory_paths(manifest["files"]))
    if (evidence.get("mode") != "source" or evidence.get("manifest") != manifest
            or evidence.get("passed") is not True
            or set(evidence.get("observations", {})) != originals
            or not all(confirmed(s) for s in evidence["observations"].values())
            or len({stable_id(s) for s in evidence["observations"].values()}) != len(originals)):
        raise ValueError("A successful matching pre-operation source baseline with distinct stable IDs is required")
    return evidence["observations"]


def inventory(path):
    data = json.loads(path.read_text())
    if data.get("duplicateDirectoryPointers") or not isinstance(data.get("objects"), dict):
        raise ValueError("Invalid remote inventory or duplicate directory IDs")
    for p, entry in data["objects"].items():
        rel = pathlib.PurePosixPath(p)
        if rel.is_absolute() or ".." in rel.parts or rel.parts[:1] != ("d",):
            raise ValueError("Unexpected encrypted path in inventory")
        if (not isinstance(entry.get("size"), int) or entry["size"] < 0
                or not re.fullmatch(r"[0-9a-f]{64}", str(entry.get("sha256")))):
            raise ValueError("Invalid encrypted object evidence")
    return data["objects"]


def verify_remote(mode, before_path, after_path, plan_path):
    if not any((before_path, after_path, plan_path)):
        return "not-checked"
    if mode not in ("rename", "delete") or not all((before_path, after_path, plan_path)):
        raise ValueError("Rename/delete remote evidence requires before, after and exact independently mapped plan")
    before, after = inventory(before_path), inventory(after_path)
    plan = json.loads(plan_path.read_text())
    expected = dict(before)
    if mode == "delete":
        removed = plan.get("removed")
        if not isinstance(removed, list) or not removed or len(set(removed)) != len(removed):
            raise ValueError("Expected nonempty exact removed-object plan")
        for old in removed:
            if old not in before:
                raise ValueError("Removed object not present in baseline")
            expected.pop(old)
    else:
        moves = plan.get("moves")
        if not isinstance(moves, dict) or not moves or len(set(moves.values())) != len(moves):
            raise ValueError("Expected nonempty exact encrypted pointer/file move plan")
        for old, new in moves.items():
            if old not in before or new in before or old == new:
                raise ValueError("Invalid encrypted relocation plan")
            expected[new] = expected.pop(old)
    if expected != after:
        raise ValueError("Remote object inventory deviates from exact planned mutations")
    return "exact-inventory-matches-supplied-mapping"


def verify(root, manifest, mode, cold=False, baseline=None, remote=None):
    if not root.is_dir() or root.is_symlink():
        raise ValueError("Fixture root unavailable; cannot infer deletion")
    files = manifest["files"]
    dirs = directory_paths(files)
    all_originals = set(files) | set(dirs)
    errors, observations, blocks = [], {}, {}
    expected = {}
    absent = set()
    if mode != "source" and baseline is None:
        raise ValueError("Baseline required before operation; no inferred success")
    for src in sorted(all_originals):
        if mode in ("source", "copy"):
            expected[src] = (src, "same")
        if mode in ("copy", "move", "rename"):
            expected[destination(src, mode)] = (src, "different" if mode == "copy" else "same")
        if mode in ("move", "rename", "delete"):
            absent.add(src)
    # Check all absent paths, including top-level directories, without
    # interpreting a missing root or an unavailable File Provider as success.
    for rel in sorted(absent):
        try:
            checked_path(root, rel).lstat()
        except FileNotFoundError:
            continue
        except Exception as exc:
            errors.append(f"{rel}: cannot prove local absence: {exc}")
        else:
            errors.append(f"{rel}: original path remains")
    for rel, (src, rule) in expected.items():
        try:
            p = checked_path(root, rel)
            state = diag.evaluate(p)
            observations[rel] = state
            if not confirmed(state):
                raise ValueError("Unconfirmed, excluded, errored or missing stable identity")
            if rule == "different" and stable_id(state) in {stable_id(s) for s in baseline.values()}:
                raise ValueError("Copy reused an original stable identity")
            if baseline is not None and rule == "same" and stable_id(state) != stable_id(baseline[src]):
                raise ValueError("Original stable identity changed")
            if src in files:
                st = p.stat()
                if st.st_size != files[src]["size"]:
                    raise ValueError("Content length mismatch")
                # Capture every required block count BEFORE any content reads.
                if cold and (mode == "source" or rel != src):
                    blocks[rel] = st.st_blocks
                    if st.st_blocks != 0:
                        raise ValueError("Cold read not proven: physical blocks nonzero")
        except Exception as exc:
            errors.append(f"{rel}: {exc}")
    if len({stable_id(s) for s in observations.values() if stable_id(s)}) != len(observations):
        errors.append("Multiple observed paths reuse a stable identity")
    # Check group scaffold accessibility (delete must not pass solely because
    # the entire domain vanished). These controls survive every planned mode.
    for group in GROUPS:
        try:
            for scaffold in (f"{group}/source", f"{group}/{DEST}"):
                if not checked_path(root, scaffold).is_dir():
                    raise ValueError("Fixture scaffold unavailable")
        except Exception as exc:
            errors.append(f"{group}: {exc}")
    # Deliberately avoid triggering hydration after a failed pre-read gate.
    if not errors:
        for rel, (src, _) in expected.items():
            if src not in files:
                continue
            try:
                if digest(checked_path(root, rel)) != files[src]["sha256"]:
                    raise ValueError("Content hash mismatch")
            except Exception as exc:
                errors.append(f"{rel}: {exc}")
    remote_scope = "not-checked"
    try:
        if remote:
            remote_scope = verify_remote(mode, *remote)
    except Exception as exc:
        errors.append(f"Remote evidence: {exc}")
    # A local deletion/rename does not prove encrypted remote mutation. Require
    # supplied exact physical evidence before calling these modes fully passed.
    if mode in ("delete", "rename") and remote_scope == "not-checked":
        errors.append("Remote encrypted inventory evidence missing; local observation only")
    return {"mode": mode, "manifest": manifest, "samples": len(files),
            "passed": not errors, "observations": observations,
            "coldBlocksBeforeContentRead": blocks, "remoteScope": remote_scope,
            "scope": "local File Provider identity/content; remote only when explicitly supplied",
            "errors": errors}


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("mode", choices=["prepare", "source", "copy", "move", "rename", "delete"])
    ap.add_argument("--protocol", required=True, choices=sorted(PROTOCOLS))
    ap.add_argument("--run", required=True)
    ap.add_argument("--manifest", required=True, type=pathlib.Path)
    ap.add_argument("--baseline", type=pathlib.Path, help="Successful source JSON captured before operation")
    ap.add_argument("--cold", action="store_true", help="Require zero blocks before reads; first perform Finder Remove Download")
    ap.add_argument("--remote-before", type=pathlib.Path)
    ap.add_argument("--remote-after", type=pathlib.Path)
    ap.add_argument("--remote-plan", type=pathlib.Path)
    ap.add_argument("--allow-write", action="store_true", help="Explicitly permit creating a NEW synthetic fixture only")
    ap.add_argument("--dry-run", action="store_true", help="Print plan without filesystem access or test operations")
    args = ap.parse_args()
    root = root_for(args.protocol, args.run)
    data = expected_manifest(args.protocol, args.run)
    if args.mode not in ("prepare", "source") and args.baseline is None:
        ap.error("--baseline required before verifying an operation")
    if args.cold and args.mode in ("prepare", "delete"):
        ap.error("--cold requires a content verification mode")
    if args.mode == "prepare" and not args.allow_write and not args.dry_run:
        ap.error("prepare requires --allow-write")
    if args.dry_run:
        print(json.dumps({"mode": args.mode, "root": str(root), "manifest": str(args.manifest),
                          "files": data["files"], "destination": DEST, "executed": False,
                          "passed": False, "status": "planned-only"}, indent=2))
        return 0
    if args.mode == "prepare":
        prepare(root, args.manifest, data)
        print(root)
        return 0
    data = load_manifest(args.manifest, args.protocol, args.run)
    baseline = read_baseline(args.baseline, data) if args.baseline else None
    result = verify(root, data, args.mode, args.cold, baseline,
                    (args.remote_before, args.remote_after, args.remote_plan))
    print(json.dumps(result, ensure_ascii=False, indent=2))
    return 0 if result["passed"] else 1


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, ValueError, TypeError, KeyError) as exc:
        print(json.dumps({"passed": False, "errors": [str(exc)]}), file=sys.stderr)
        sys.exit(1)
