#!/usr/bin/env python3
"""Read-only macOS File Provider item diagnosis. No hydrate, retry or DB writes."""
import argparse
import json
import pathlib
import re
import subprocess
import sys
import time

FLAGS = ("isUploaded", "isUploading", "isDownloaded", "isDownloading", "hasUnresolvedConflicts", "isExcludedFromSync")
ERRORS = ("uploadingError", "downloadingError")
IDENTIFIERS = ("itemIdentifier", "parentItemIdentifier")

def parse_evaluate(output):
    values = {}
    for name in FLAGS:
        match = re.search(r"^\s*" + name + r" = ([01]);\s*$", output, re.M)
        values[name] = bool(int(match.group(1))) if match else None
    for name in ERRORS + IDENTIFIERS:
        match = re.search(r"^\s*" + name + r" = (.*);\s*$", output, re.M)
        values[name] = match.group(1) if match else None
    # Finder may report isUploaded=1 for a deliberately local-only item.
    values["excludedDecoration"] = bool(re.search(r"^com\.clouddrive\.decoration\.excluded:", output, re.M))
    values["confirmed"] = values["isExcludedFromSync"] is not True and not values["excludedDecoration"] and values["isUploaded"] is True and values["isUploading"] is False and values["uploadingError"] is None and values["hasUnresolvedConflicts"] is not True
    return values

def evaluate(path):
    p = pathlib.Path(path).expanduser().absolute()
    base = pathlib.Path.home() / "Library/CloudStorage"
    if not p.is_relative_to(base) or not p.relative_to(base).parts[0].startswith("CloudDrive-"):
        raise ValueError("Expected an explicitly selected CloudDrive File Provider item")
    result = subprocess.run(["/usr/bin/fileproviderctl", "evaluate", str(p)], capture_output=True, text=True, timeout=25)
    if result.returncode:
        raise RuntimeError("fileproviderctl evaluate failed: " + result.stderr.strip())
    values = parse_evaluate(result.stdout)
    if values["isUploaded"] is None:
        raise RuntimeError("No recognized File Provider state; do not infer success")
    values.update(path=str(p), blocks=p.stat().st_blocks)
    return values

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("paths", nargs="+")
    parser.add_argument("--wait", type=int, default=0, help="Wait up to N seconds for upload confirmation (read only)")
    args = parser.parse_args()
    deadline = time.monotonic() + max(0, args.wait)
    while True:
        states = []
        for path in args.paths:
            try: states.append(evaluate(path))
            except Exception as error: states.append({"path": path, "confirmed": False, "diagnosticError": str(error)})
        if all(s["confirmed"] for s in states) or time.monotonic() >= deadline:
            print(json.dumps(states, ensure_ascii=False, indent=2))
            return 0 if all(s["confirmed"] for s in states) else 1
        time.sleep(2)

if __name__ == "__main__": sys.exit(main())
