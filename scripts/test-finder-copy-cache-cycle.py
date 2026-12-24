#!/usr/bin/env python3
"""Optional read-only verifier for native Finder repeated copy/delete on synthetic WebDAV.
The operator creates/evicts/duplicates/deletes through Finder, never through this script.
The manifest is a JSON map of Source/<relative file> to {size, sha256}. No secrets.
"""
import argparse
import hashlib
import importlib.util
import json
import pathlib
import re
import subprocess

HERE = pathlib.Path(__file__).resolve().parent
DOMAINS = {
    "CloudDrive-CD-Live-WebDAV": "19C05077-4BB0-4968-9256-F7E703421AB5",
    "CloudDrive-CD-Live-WebDAV-MBP": "46BCB1CC-1172-4614-AA74-149A39820C01",
}

def module(name):
    spec = importlib.util.spec_from_file_location(name, HERE / name)
    result = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(result)
    return result

def sha(path):
    h = hashlib.sha256()
    with path.open("rb") as f:
        for block in iter(lambda: f.read(1024 * 1024), b""):
            h.update(block)
    return h.hexdigest()

def require(condition, message):
    if not condition:
        raise ValueError(message)

def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("stage", choices=["baseline", "cache-state", "copies", "deleted"])
    p.add_argument("--mount", choices=DOMAINS, required=True)
    p.add_argument("--run", required=True)
    p.add_argument("--manifest", type=pathlib.Path, required=True)
    p.add_argument("--cipher-root", type=pathlib.Path, required=True)
    p.add_argument("--evidence", type=pathlib.Path, required=True,
                   help="Dedicated test evidence directory outside the vault")
    p.add_argument("--tag", required=True)
    p.add_argument("--copy", action="append", default=[])
    p.add_argument("--cache-mode", choices=["local", "cloud", "mixed"])
    a = p.parse_args()
    require(re.fullmatch(r"CD-(?:concurrent-copy-cycle|progress-copy)-[A-Za-z0-9-]{8,65}", a.run), "Explicit disposable test run required")
    require(re.fullmatch(r"[A-Za-z0-9-]{1,60}", a.tag), "Invalid evidence tag")
    root = pathlib.Path.home() / "Library/CloudStorage" / a.mount
    observed = subprocess.check_output(["/usr/bin/xattr", "-p", "com.apple.file-provider-domain-id", str(root)], text=True).strip()
    require(observed == "net.aabg.CloudDrive.CloudDriveFileProvider/vault-" + DOMAINS[a.mount], "Exact domain mismatch")
    require(not root.is_symlink(), "Unexpected mount symlink")
    run = root / a.run
    require(run.is_dir() and not run.is_symlink(), "Test run unavailable")
    cipher = a.cipher_root.resolve(strict=True)
    require(not a.cipher_root.is_symlink() and cipher.name == a.mount.removeprefix("CloudDrive-"), "Exact isolated ciphertext root required")
    evidence = a.evidence.resolve()
    require(not evidence.is_relative_to(root.resolve()) and not evidence.is_relative_to(cipher), "Evidence cannot be inside test vault")
    evidence.mkdir(parents=True, exist_ok=True)
    manifest = json.loads(a.manifest.read_text())
    files = {}
    for path, value in manifest.items():
        rel = pathlib.PurePosixPath(path)
        require(not rel.is_absolute() and len(rel.parts) > 1 and rel.parts[0] == "Source" and ".." not in rel.parts,
                "Invalid manifest path")
        require(re.fullmatch("[a-f0-9]{64}", value["sha256"]) and 0 <= value["size"] <= 64 * 1024 * 1024, "Invalid manifest payload")
        files[str(rel.relative_to("Source"))] = value
    require(0 < len(files) <= 100, "Only small synthetic manifests permitted")
    dirs = {str(d) for f in files for d in pathlib.PurePosixPath(f).parents}
    diag = module("diagnose-fileprovider-item.py")
    scanner = module("inspect-cryptomator-fixture.py")

    def shape(name, verify_content):
        require(name == "Source" or (name.startswith("Source_") and pathlib.PurePosixPath(name).name == name), "Only known test copy names allowed")
        base = run / name
        require(base.is_dir() and not base.is_symlink(), "Copy directory missing")
        actual = {str(k.relative_to(base)) for k in base.rglob("*") if k.name != ".DS_Store"}
        require(actual == (set(files) | dirs) - {"."}, "Tree membership mismatch")
        result = {}
        for rel in sorted(set(files) | dirs):
            path = base / rel
            require(not path.is_symlink(), "Unexpected symlink")
            state = diag.evaluate(path)
            require(state["confirmed"] and state["itemIdentifier"], "Item not fully synchronized")
            if rel in files:
                require(path.stat().st_size == files[rel]["size"], "File size mismatch")
                if verify_content:
                    require(sha(path) == files[rel]["sha256"], "Content digest mismatch")
            result[rel] = {"id": state["itemIdentifier"], "downloaded": state["isDownloaded"], "blocks": path.stat().st_blocks}
        require(len({v["id"] for v in result.values()}) == len(result), "Identity collision")
        return result

    def ids(state):
        return {v["id"] for v in state.values()}

    def physical_delta(old, new, added):
        before, after = old["objects"], new["objects"]
        require(len(after.keys() - before.keys()) == added and not before.keys() - after.keys()
                and all(before[k] == after[k] for k in before), "Unexpected physical ciphertext change")
        require(old["duplicateDirectoryPointers"] == new["duplicateDirectoryPointers"], "New duplicate directory pointer")
        return {"added": added, "removed": 0, "changed": 0}

    report = {}
    baseline = evidence / "baseline.json"
    if a.stage == "cache-state":
        require(a.cache_mode is not None, "Supply expected cache mode before native copy")
        result = shape("Source", False)
        local = [k for k in files if result[k]["downloaded"] and result[k]["blocks"] > 0]
        cloud = [k for k in files if not result[k]["downloaded"] and result[k]["blocks"] == 0]
        require(len(local) + len(cloud) == len(files), "Ambiguous cache state")
        require((a.cache_mode == "local" and not cloud) or (a.cache_mode == "cloud" and not local)
                or (a.cache_mode == "mixed" and local and cloud), "Unexpected cache state")
        report = {"source": result, "local": len(local), "cloud": len(cloud)}
    elif a.stage == "baseline":
        require(not baseline.exists() and not a.copy, "Never overwrite baseline")
        report = {"source": shape("Source", True), "inventory": scanner.scan(cipher)}
    else:
        old = json.loads(baseline.read_text())
        state = shape("Source", True)
        require({k:v["id"] for k,v in state.items()} == {k:v["id"] for k,v in old["source"].items()}, "Original identities changed")
        inv = scanner.scan(cipher)
        if a.stage == "copies":
            require(a.copy and len(set(a.copy)) == len(a.copy), "Explicit distinct native copies required")
            copies = {n:shape(n, True) for n in a.copy}
            seen = ids(state)
            for c in copies.values():
                require(not (seen & ids(c)), "Source/copy identity reused")
                seen |= ids(c)
            for prior in evidence.glob("copies-*.json"):
                for prior_copy in json.loads(prior.read_text())["copies"].values():
                    require(not (ids(prior_copy) & (seen - ids(state))), "Previously retired copy identity reused")
            # Each directory adds a pointer and authenticated ID backup. Longer
            # names are already covered by the separate native format matrix.
            delta = physical_delta(old["inventory"], inv, len(a.copy) * (len(files) + 2 * len(dirs)))
            report = {"source": state, "copies": copies, "delta": delta, "inventory": inv}
        else:
            require({k.name for k in run.iterdir() if k.name != ".DS_Store"} == {"Source"}, "Native copies remain visible")
            report = {"source": state, "delta": physical_delta(old["inventory"], inv, 0), "inventory": inv}
    dest = baseline if a.stage == "baseline" else evidence / (a.stage + "-" + a.tag + ".json")
    require(not dest.exists(), "Never overwrite existing evidence")
    with dest.open("x") as f:
        json.dump(report, f, ensure_ascii=False, indent=2)
    print(json.dumps({"passed": True, "stage": a.stage, "tag": a.tag, "delta": report.get("delta"),
                      "local": report.get("local"), "cloud": report.get("cloud")}, ensure_ascii=False))

if __name__ == "__main__":
    main()
