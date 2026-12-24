#!/usr/bin/env python3
"""Read-only verifier for actual Finder retention state in synthetic WebDAV.
Operator pins/unpins via Finder; this script never downloads unpinned data,
changes file policy, or modifies a cloud object.
"""
import argparse
import hashlib
import importlib.util
import json
import pathlib
import re
import subprocess
import time

HERE = pathlib.Path(__file__).resolve().parent
MOUNTS = {
    "CloudDrive-CD-Live-WebDAV": "19C05077-4BB0-4968-9256-F7E703421AB5",
    "CloudDrive-CD-Live-WebDAV-MBP": "46BCB1CC-1172-4614-AA74-149A39820C01",
}


def require(ok, message):
    if not ok:
        raise ValueError(message)


def digest(path):
    h = hashlib.sha256()
    with path.open("rb") as f:
        for data in iter(lambda: f.read(1024 * 1024), b""):
            h.update(data)
    return h.hexdigest()


def inspect(path, expected_plain_directory_id=None):
    result = subprocess.check_output(["/usr/bin/fileproviderctl", "evaluate", str(path)], text=True, timeout=20)
    def flag(key):
        match = re.search(r"^\s*" + re.escape(key) + r" = ([01]);\s*$", result, re.M)
        require(match is not None, "Missing native flag " + key)
        return match.group(1) == "1"
    identity = re.search(r"^\s*itemIdentifier = \"?(fp_[A-Za-z0-9-]+)\"?;\s*$", result, re.M)
    if identity is not None:
        stable_id = identity.group(1)
    else:
        # Legacy direct directories may expose their exact namespace key.
        # Permit it only for the explicitly scoped synthetic plain directory.
        plain = re.search(r'^\s*itemIdentifier = "([^"]+)";\s*$', result, re.M)
        require(expected_plain_directory_id is not None and plain is not None
                and plain.group(1) == expected_plain_directory_id, "Missing stable File Provider identity")
        stable_id = plain.group(1)
    return {"id": stable_id, "direct": flag('"retention.canUnpin"'),
            "canPin": flag('"retention.canPin"'), "pinned": bool(re.search(r"^com\.clouddrive\.decoration\.pinned:", result, re.M)),
            "downloaded": flag("isDownloaded"), "uploaded": flag("isUploaded"),
            "uploading": flag("isUploading"), "downloading": flag("isDownloading"),
            "blocks": path.stat().st_blocks}


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--mount", required=True)
    p.add_argument("--domain-id", help="Exact UUID for an isolated plain WebDAV mount")
    p.add_argument("--run", required=True)
    p.add_argument("--manifest", type=pathlib.Path, required=True)
    p.add_argument("--direct", action="append", default=[], help="Expected explicitly pinned relative path; repeat as needed")
    p.add_argument("--allow-pending-download", action="store_true", help="Only verify policy while offline; do not claim content hydrated")
    p.add_argument("--timeout", type=float, default=60)
    p.add_argument("--cipher-root", type=pathlib.Path)
    p.add_argument("--cipher-baseline", type=pathlib.Path)
    p.add_argument("--plain-root", type=pathlib.Path, help="Exact physical synthetic run root")
    p.add_argument("--evidence", type=pathlib.Path, required=True)
    a = p.parse_args()
    require(re.fullmatch(r"CD-(?:progress-copy|retention|Pin-47)-[A-Za-z0-9-]{8,65}", a.run), "Disposable test run required")
    require(0 < a.timeout <= 120, "Bounded timeout required")
    plain_mode = re.fullmatch(r"CloudDrive-CD-Plain-WebDAV-[0-9]{6}", a.mount) is not None
    require(a.mount in MOUNTS or plain_mode, "Only isolated WebDAV fixtures are allowed")
    expected_domain = a.domain_id if plain_mode else MOUNTS[a.mount]
    require(expected_domain is not None and re.fullmatch(r"[0-9A-Fa-f-]{36}", expected_domain), "Exact fixture UUID required")
    mount = pathlib.Path.home() / "Library/CloudStorage" / a.mount
    domain = subprocess.check_output(["/usr/bin/xattr", "-s", "-p", "com.apple.file-provider-domain-id", str(mount)], text=True, timeout=20).strip()
    require(domain == "net.aabg.CloudDrive.CloudDriveFileProvider/vault-" + expected_domain and not mount.is_symlink(), "Wrong File Provider domain")
    root = mount / a.run
    require(root.is_dir() and not root.is_symlink(), "Wrong run")
    evidence = a.evidence.resolve()
    require(not evidence.is_relative_to(mount.resolve()) and not evidence.exists(), "Evidence must be new and outside provider")
    files = json.loads(a.manifest.read_text())
    require(0 < len(files) <= 100, "Only a bounded synthetic manifest is allowed")
    dirs = set()
    for rel, meta in files.items():
        path = pathlib.PurePosixPath(rel)
        allowed = ((len(path.parts) > 1 and path.parts[0] == "Source")
                   or (a.run.startswith("CD-Pin-47-") and
                       (rel == "Independent.bin" or (len(path.parts) > 1 and path.parts[0] == "DownloadTree"))))
        require(not path.is_absolute() and allowed and ".." not in path.parts, "Invalid file path")
        require(re.fullmatch(r"[a-f0-9]{64}", meta["sha256"]) and 0 <= meta["size"] <= 64 * 1024 * 1024, "Invalid hash or size")
        dirs |= {str(q) for q in path.parents if str(q) != "."}
    paths = set(files) | dirs
    direct = set(a.direct)
    require(direct <= paths and len(a.direct) == len(direct), "Unknown or duplicate explicit pin")
    expected_effective = {rel for rel in paths if any(rel == d or rel.startswith(d + "/") for d in direct)}
    deadline = time.monotonic() + a.timeout
    while True:
        try:
            result = {}
            for rel in sorted(paths):
                path = root / rel
                require(not path.is_symlink() and (path.is_dir() if rel in dirs else path.is_file()), "Unexpected item type: " + rel)
                state = inspect(path, "/" + a.run + "/" + rel if plain_mode and rel in dirs else None)
                require(state["direct"] == (rel in direct) and state["canPin"] == (rel not in direct), "Direct menu intent mismatch: " + rel)
                require(state["pinned"] == (rel in expected_effective), "Effective pin mismatch: " + rel)
                require(state["uploaded"] and not state["uploading"], "Unexpected upload status: " + rel)
                if rel in files and rel in expected_effective and not a.allow_pending_download:
                    require(state["downloaded"] and not state["downloading"] and (files[rel]["size"] == 0 or state["blocks"] > 0), "Pinned file not hydrated: " + rel)
                    require(path.stat().st_size == files[rel]["size"] and digest(path) == files[rel]["sha256"], "Pinned file content mismatch: " + rel)
                result[rel] = state
            require(len({v["id"] for v in result.values()}) == len(result), "Identity collision")
            break
        except (ValueError, subprocess.CalledProcessError, subprocess.TimeoutExpired) as e:
            if time.monotonic() >= deadline:
                raise
            time.sleep(1)
    require(not (a.cipher_root and a.plain_root), "Specify one physical fixture")
    require(bool(a.cipher_root or a.plain_root) == bool(a.cipher_baseline), "Supply both physical comparison parameters or neither")
    if a.plain_root:
        require(plain_mode and a.plain_root.name == a.run and not a.plain_root.is_symlink()
                and a.plain_root.parent.name == a.mount.removeprefix("CloudDrive-"), "Wrong physical plain fixture")
        physical = a.plain_root.resolve(strict=True)
        actual = {str(p.relative_to(physical)): {"size": p.stat().st_size, "sha256": digest(p)}
                  for p in physical.rglob("*") if p.is_file() and p.name != ".DS_Store"}
        require(actual == json.loads(a.cipher_baseline.read_text()), "Physical plain content changed")
    if a.cipher_root:
        cipher = a.cipher_root.resolve(strict=True)
        require(not a.cipher_root.is_symlink() and cipher.name == a.mount.removeprefix("CloudDrive-") and not evidence.is_relative_to(cipher), "Wrong ciphertext fixture")
        spec = importlib.util.spec_from_file_location("scanner", HERE / "inspect-cryptomator-fixture.py")
        scanner = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(scanner)
        require(scanner.scan(cipher) == json.loads(a.cipher_baseline.read_text()), "Physical ciphertext changed")
    evidence.parent.mkdir(parents=True, exist_ok=True)
    with evidence.open("x") as f:
        json.dump({"direct": sorted(direct), "effective": sorted(expected_effective), "items": result, "physicalUnchanged": bool(a.cipher_root or a.plain_root)}, f, indent=2, ensure_ascii=False)
    print(f"PASS {len(result)} items, {len(direct)} direct, {len(expected_effective)} effective, physical comparison={bool(a.cipher_root or a.plain_root)}")


if __name__ == "__main__":
    main()
