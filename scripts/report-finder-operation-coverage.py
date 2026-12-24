#!/usr/bin/env python3
"""Summarize persisted real File Provider matrix evidence; never write to a vault."""
import argparse
import hashlib
import json
from pathlib import Path

PROTOCOLS = ("WebDAV", "S3", "FTP", "FTPS", "SMB", "NFS")
GROUPS = (
    ("01-single-file", "单文件"),
    ("02-single-folder", "单文件夹"),
    ("03-multiple-files", "多文件"),
    ("04-multiple-folders", "多文件夹"),
    ("05-mixed", "文件与文件夹混选"),
    ("06-nested-mixed", "混选且多层嵌套"),
)
PHASES = (("added", "新增"), ("modified", "修改"), ("copied", "复制"),
          ("renamed", "重命名"), ("moved", "移动"), ("deleted", "删除"))
def read_phase(root, protocol, phase):
    path = root / protocol / (phase + ".json")
    if not path.is_file():
        return None, None
    raw = path.read_bytes()
    data = json.loads(raw)
    manifest = data.get("manifest", {})
    expected_mount = {"CloudDrive-CD-Live-" + protocol, "CloudDrive-CD-Live-" + protocol + "-MBP"}
    if data.get("phase") != phase or manifest.get("mount") not in expected_mount:
        raise ValueError(f"Wrong evidence identity: {path}")
    return data, hashlib.sha256(raw).hexdigest()

def group_covered(data, group, phase):
    if not data or data.get("passed") is not True or data.get("errors"):
        return False
    expected = set(data["expectedFiles"]) | set(data["expectedDirectories"])
    scoped = {x for x in expected if x.startswith(group + "/")}
    if not scoped or not all(data["states"].get(x, {}).get("confirmed") is True for x in scoped):
        return False
    # Each stage retains an expected nonempty set of file contents for the
    # group. The phase verifier has independently checked the complete tree,
    # identities, exact SHA-256 and the physical ciphertext change set.
    return any(x.startswith(group + "/") for x in data["expectedFiles"])

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("evidence", type=Path)
    args = parser.parse_args()
    results = {}
    identities = {}
    for protocol in PROTOCOLS:
        for phase, _ in PHASES:
            data, digest = read_phase(args.evidence, protocol, phase)
            results[protocol, phase] = data, digest
            if data:
                ident = (data["manifest"]["mount"], data["manifest"]["domain"], data["manifest"]["run"])
                if identities.setdefault(protocol, ident) != ident:
                    raise ValueError(f"Mixed runs/domains for {protocol}")
    rows = []
    passed = 0
    total = len(PROTOCOLS) * len(GROUPS) * len(PHASES)
    for protocol in PROTOCOLS:
        for group, name in GROUPS:
            hits = [group_covered(results[protocol, phase][0], group, phase) for phase, _ in PHASES]
            passed += sum(hits)
            rows.append("| " + " | ".join([protocol, name] + ["通过" if hit else "未确认" for hit in hits]) + " |")
    print(f"**实机场景覆盖：{passed}/{total}，覆盖率 {100 * passed / total:.1f}%（场景矩阵，不代表源代码行覆盖率）。**")
    print("\n| 协议 | 对象组合 | " + " | ".join(label for _, label in PHASES) + " |")
    print("|" + "---|" * (2 + len(PHASES)))
    print("\n".join(rows))
    print("\n### 每库最终证据\n")
    print("| 协议 | 原件文件 | 子目录（不含运行根） | Copy→Delete 移除密文 | 物理差异 | 最终 JSON SHA-256 |")
    print("|---|---:|---:|---:|---|---|")
    for protocol in PROTOCOLS:
        old, _ = results[protocol, "moved"]
        last, checksum = results[protocol, "deleted"]
        if old and last and old.get("passed") and last.get("passed"):
            before, after = old["inventory"]["objects"], last["inventory"]["objects"]
            removed = len(set(before) - set(after))
            added = len(set(after) - set(before))
            changed = sum(before[k] != after[k] for k in before.keys() & after.keys())
            print(f"| {protocol} | {len(last['expectedFiles'])} | {len(last['expectedDirectories'])} | {removed} | 新增 {added}，变更 {changed} | `{checksum}` |")
        else:
            print(f"| {protocol} | — | — | — | 未确认 | — |")
    return 0 if passed == total else 1
if __name__ == "__main__":
    raise SystemExit(main())
