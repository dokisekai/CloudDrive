#!/usr/bin/env python3
"""Prepare and verify the six native Finder COPY groups on exact isolated WebDAV domains.

This tool never performs a copy, changes a source, or deletes anything. Use Finder
Command-C / Command-V for each source selection; the verifier then checks exact
trees, stable identities, source/copy hashes and physical ciphertext inventory.
"""
import argparse, collections, hashlib, importlib.util, json, pathlib, re, subprocess, sys

def load_module(name, filename):
    spec = importlib.util.spec_from_file_location(name, pathlib.Path(__file__).with_name(filename))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module

matrix = load_module("matrix", "test-finder-live-matrix.py")
inspect = load_module("inspect_vault", "inspect-cryptomator-fixture.py")
MOUNTS = {
    "CloudDrive-CD-Live-WebDAV": "19C05077-4BB0-4968-9256-F7E703421AB5",
    "CloudDrive-CD-Live-WebDAV-MBP": "46BCB1CC-1172-4614-AA74-149A39820C01",
}
DEST = "CopyDestination"
SRC = "CopySource"
LONG = "长文件名" * 18 + ".bin"
# Explicit empty directories are part of the expected tree.
GROUPS = {
    "01-single-file": (["single.bin"], []),
    "02-single-folder": (["folder/root.bin"], ["folder/empty"]),
    "03-multiple-files": (["a.bin", "b.bin", "zero.bin"], []),
    "04-multiple-folders": (["alpha/a.bin", "beta/b.bin", "gamma/c.bin"], ["beta/empty"]),
    "05-mixed": (["file.bin", "folder/child.bin", "other.bin"], []),
    "06-nested-mixed": (["a.bin", "b.bin", "treeA/root.bin", "treeA/one/two/three/deep.bin",
                        "treeB/root.bin", "treeB/中文/二层/" + LONG, "treeB/中文/second.bin"],
                       ["treeA/one/empty", "treeB/empty"]),
}

def fixture(mount, run):
    if mount not in MOUNTS or not re.fullmatch(r"CD-native-copy-[A-Za-z0-9-]{1,65}", run):
        raise ValueError("Exact isolated mount and unique CD-native-copy-* run required")
    base = pathlib.Path.home() / "Library/CloudStorage" / mount
    if base.is_symlink() or not base.is_dir():
        raise ValueError("Isolated domain unavailable")
    expected = "net.aabg.CloudDrive.CloudDriveFileProvider/vault-" + MOUNTS[mount]
    if subprocess.check_output(["/usr/bin/xattr", "-p", "com.apple.file-provider-domain-id", str(base)], text=True).strip() != expected:
        raise ValueError("Wrong File Provider domain")
    return base / run

def manifest(mount, run):
    files, dirs = {}, set()
    for group, (paths, empty) in GROUPS.items():
        for name in paths:
            rel = str(pathlib.PurePosixPath(group, SRC, name))
            size = 0 if name == "zero.bin" else 49157 + 509 * len(files)
            if name.endswith("deep.bin"): size += 2 * 1024 * 1024
            payload = hashlib.shake_256(rel.encode()).digest(size)
            files[rel] = {"size": size, "sha256": hashlib.sha256(payload).hexdigest()}
        for name in paths + empty:
            p = pathlib.PurePosixPath(group, SRC, name)
            if name in empty: dirs.add(str(p))
            dirs.update(str(parent) for parent in p.parents if len(parent.parts) >= 3)
    return {"mount": mount, "run": run, "files": files, "directories": sorted(dirs)}

def destination(rel):
    group, src, *tail = pathlib.PurePosixPath(rel).parts
    if src != SRC: raise ValueError("Invalid source")
    return str(pathlib.PurePosixPath(group, DEST, *tail))

def prepare(root, data, out):
    if root.exists() or root.is_symlink() or out.exists() or out.is_symlink():
        raise FileExistsError("Refuse to modify an existing fixture or manifest")
    root.mkdir()
    for group in GROUPS:
        (root / group / SRC).mkdir(parents=True)
        (root / group / DEST).mkdir()
    for rel in sorted(data["directories"], key=lambda p: len(pathlib.PurePosixPath(p).parts)):
        matrix.checked_path(root, rel).mkdir(parents=True, exist_ok=True)
    for rel, item in data["files"].items():
        p = matrix.checked_path(root, rel)
        with p.open("xb") as stream:
            stream.write(hashlib.shake_256(rel.encode()).digest(item["size"]))
    with out.open("x") as stream: json.dump(data, stream, indent=2, ensure_ascii=False)

def expected_paths(data, copied):
    entries = dict.fromkeys(list(data["files"]) + data["directories"])
    for group in GROUPS:
        entries[group] = None
        entries[f"{group}/{SRC}"] = None
        entries[f"{group}/{DEST}"] = None
    if copied:
        entries.update({destination(rel): rel for rel in list(data["files"]) + data["directories"]})
    return entries

def verify(root, data, *, baseline=None, cold=False, inventory=None, evaluate=None):
    evaluate = evaluate or matrix.diag.evaluate
    copied = baseline is not None
    expected = expected_paths(data, copied)
    errors, states, blocks = [], {}, {}
    files = data["files"]
    if copied and (baseline.get("manifest") != data or not baseline.get("passed")
                   or baseline.get("copied") or set(baseline.get("states", {})) != set(expected_paths(data, False))):
        raise ValueError("Exact successful source baseline required")
    if not root.is_dir() or root.is_symlink(): raise ValueError("Fixture missing")
    # No unexpected empty directories, files, package children or symlinks.
    actual = {str(p.relative_to(root)) for p in root.rglob("*") if not p.name.startswith(".DS_Store")}
    if actual != set(expected):
        errors.append({"missing": sorted(set(expected)-actual), "unexpected": sorted(actual-set(expected))})
    for rel, original in sorted(expected.items()):
        src = original or rel
        try:
            p = matrix.checked_path(root, rel)
            state = evaluate(p)
            states[rel] = state
            if not matrix.confirmed(state): raise ValueError("Not confirmed or excluded")
            ident = matrix.stable_id(state)
            if copied and original is None and ident != matrix.stable_id(baseline["states"][rel]):
                raise ValueError("Original/scaffold stable identity changed")
            if copied and original is not None and ident in {matrix.stable_id(s) for s in baseline["states"].values()}:
                raise ValueError("Copy reused a pre-existing identity")
            if src in files:
                if not p.is_file() or p.stat().st_size != files[src]["size"]: raise ValueError("File size/type mismatch")
                if cold and original is not None:
                    blocks[rel] = p.stat().st_blocks
                    if blocks[rel] != 0: raise ValueError("Target not cold")
            elif not p.is_dir(): raise ValueError("Directory type mismatch")
        except Exception as exc: errors.append({"path": rel, "error": str(exc)})
    if len({matrix.stable_id(s) for s in states.values()}) != len(states):
        errors.append("Stable identity reused within tree")
    if not errors:
        for rel, original in expected.items():
            src = original or rel
            if src in files and matrix.digest(root / rel) != files[src]["sha256"]:
                errors.append({"path": rel, "error": "SHA-256 mismatch"})
    if inventory is not None and inventory.get("duplicateDirectoryPointers"):
        errors.append("Duplicate Cryptomator directory IDs")
    remote = "not-checked"
    if copied and inventory is not None:
        old = baseline.get("inventory")
        if old is None: errors.append("Missing source ciphertext baseline")
        else:
            before, after = old["objects"], inventory["objects"]
            if any(after.get(key) != value for key, value in before.items()):
                errors.append("Existing ciphertext removed or changed")
            additions = {k:v for k,v in after.items() if k not in before}
            counts = collections.Counter(pathlib.PurePosixPath(k).name for k in additions)
            dirs = len(data["directories"])
            if counts["dir.c9r"] != dirs or counts["dirid.c9r"] != dirs:
                errors.append("Incorrect independent directory pointer/backup count")
            wrappers = sum(1 for rel in files if pathlib.PurePosixPath(rel).name == LONG)
            if counts["name.c9s"] != wrappers:
                errors.append("Incorrect shortened-name sidecar count")
            if len(additions) != len(files) + dirs*2 + wrappers:
                errors.append("Unexpected/missing ciphertext objects")
            remote = "physical inventory and independent directory pointers checked"
    elif copied:
        errors.append("Physical ciphertext proof required")
    return {"passed": not errors, "copied": copied, "manifest": data, "states": states,
            "coldBlocks": blocks, "inventory": inventory, "remoteScope": remote, "errors": errors}

def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("mode", choices=["prepare","source","copy"])
    p.add_argument("--mount", choices=MOUNTS, required=True)
    p.add_argument("--run", required=True)
    p.add_argument("--manifest", type=pathlib.Path, required=True)
    p.add_argument("--baseline", type=pathlib.Path)
    p.add_argument("--cipher-root", type=pathlib.Path)
    p.add_argument("--cold", action="store_true")
    p.add_argument("--allow-write", action="store_true")
    a = p.parse_args()
    root = fixture(a.mount, a.run)
    expected = manifest(a.mount, a.run)
    if a.mode == "prepare":
        if not a.allow_write: p.error("prepare requires --allow-write")
        prepare(root, expected, a.manifest)
        print(root)
        return 0
    if json.loads(a.manifest.read_text()) != expected: raise ValueError("Manifest mismatch")
    if a.mode == "copy" and not a.baseline: p.error("copy requires --baseline")
    if not a.cipher_root or a.cipher_root.name != a.mount.removeprefix("CloudDrive-"):
        p.error("Exact matching explicit CD-Live ciphertext root required")
    result = verify(root, expected, baseline=json.loads(a.baseline.read_text()) if a.baseline else None,
                    cold=a.cold, inventory=inspect.scan(a.cipher_root))
    print(json.dumps(result, ensure_ascii=False, indent=2))
    return 0 if result["passed"] else 1

if __name__ == "__main__":
    try: sys.exit(main())
    except (OSError, ValueError, KeyError) as exc:
        print(json.dumps({"passed": False, "error": str(exc)}, ensure_ascii=False), file=sys.stderr)
        sys.exit(1)
