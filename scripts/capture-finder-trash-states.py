#!/usr/bin/env python3
"""Capture only named synthetic test objects; no file content is read.
Use native Finder to perform all operations before running this tool.
"""
import argparse
import json
import re
import subprocess
from pathlib import Path

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--phase", required=True, choices=["before", "trash", "undo"])
parser.add_argument("--parent", required=True, type=Path)
parser.add_argument("paths", nargs="+")
args = parser.parse_args()
mount = Path.home() / "Library/CloudStorage/CloudDrive-CD-Live-WebDAV"
expected = mount / ".Trash" if args.phase == "trash" else mount / "CD-progress-copy-1224-0039"
if args.parent != expected or expected.is_symlink():
    parser.error("only the designated isolated test directory is supported")
result = {}
for relative in args.paths:
    parts = Path(relative).parts
    if not parts or not parts[0].startswith(("CD-TM-", "CD-TRASH-")) or Path(relative).is_absolute() or ".." in parts:
        parser.error("only explicitly named synthetic fixtures are permitted")
    path = expected / relative
    if path.is_symlink():
        parser.error("symbolic links are not supported by this capture")
    stat = subprocess.check_output(["/usr/bin/stat", "-f", "%Sp %Sf %b", str(path)], text=True).strip()
    report = subprocess.check_output(["/usr/bin/fileproviderctl", "evaluate", str(path)], text=True, stderr=subprocess.STDOUT)
    def field(name):
        values = re.findall(r"^\s*" + name + r" = (.*?);$", report, re.M)
        if len(set(values)) != 1:
            raise ValueError(f"{relative}: missing or ambiguous {name}")
        return values[0]
    identity, parent, uploaded, downloaded = (
        field("itemIdentifier"), field("parentItemIdentifier"), field("isUploaded"), field("isDownloaded")
    )
    state = dict(stat=stat, parent=parent)
    if args.phase == "before":
        state.update(stable=identity, uploaded=uploaded, downloaded=downloaded)
    else:
        state.update(id=identity, upload=uploaded, download=downloaded)
    result[relative] = state
print(json.dumps(result, indent=2, ensure_ascii=False))
